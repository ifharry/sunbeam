//! BEAM dictionary tables and chunk encoders (`AtU8`, `Code`, `StrT`, `ImpT`,
//! `ExpT`, `FunT`, `LitT`, `LocT`, `Line`, `Attr`, `CInf`).

use std::collections::HashMap;

use crate::compact::{
    TAG_A, TAG_I, TAG_U, encode_a, encode_ext_alloc_list, encode_ext_float_reg,
    encode_ext_list_header, encode_ext_literal, encode_f, encode_i, encode_u, encode_unsigned,
    encode_x, encode_y,
};
use crate::error::BeamError;
use crate::etf::{EtfTerm, zlib_compress};
use crate::opcodes::{
    BEAM_FORMAT_NUMBER, CallFunTag, HeapNeed, Instruction, LineLocation, Mfa, Operand, Reg, op,
};

#[derive(Debug, Clone)]
pub(crate) struct FuncEntry {
    pub func_atom: u32,
    pub arity: u32,
    pub entry_label: u32,
}

#[derive(Debug, Clone)]
pub(crate) struct LambdaEntry {
    pub entry_label: u32,
    pub index: u32,
    pub num_free: u32,
}

/// Maintains all BEAM tables while assembling instructions into bytecode.
pub(crate) struct BeamDict {
    default_source: String,

    // 1-based atom table (index 1 = module_name).
    atoms: Vec<String>,
    atom_map: HashMap<String, u32>,

    // 0-based import table: (mod_atom, fun_atom, arity).
    imports: Vec<(u32, u32, u32)>,
    import_map: HashMap<(u32, u32, u32), u32>,

    // Exported and local functions.
    exports: Vec<FuncEntry>,
    locals: Vec<FuncEntry>,
    // Map from entry_label -> (func_atom, total_arity) for resolving FunT.
    label_to_func: HashMap<u32, (u32, u32)>,

    // String pool (`StrT`).
    strings: Vec<u8>,

    // 0-based literal table deduplicated by exact ETF bytes (keeps +0.0 vs -0.0 distinct).
    literals: Vec<Vec<u8>>,
    literal_map: HashMap<Vec<u8>, u32>,

    // 0-based lambda table (`FunT`) deduplicated by entry_label.
    lambdas: Vec<LambdaEntry>,
    lambda_map: HashMap<u32, u32>,

    // Line table (`Line`).
    // Filename 0 is the implicit `<module>.erl` (not written to Fnames).
    // Additional filenames have indices 1..=N.
    fnames: Vec<String>,
    fname_map: HashMap<String, u32>,
    // 1-based line items: (fname_idx, line_num).
    lines: Vec<(u32, u32)>,
    line_map: HashMap<(u32, u32), u32>,
    num_line_instrs: u32,

    highest_opcode: u32,
}

impl BeamDict {
    pub fn new(module_name: &str, default_source: Option<&str>) -> Result<Self, BeamError> {
        let mut dict = Self {
            default_source: default_source
                .map(|s| s.to_string())
                .unwrap_or_else(|| format!("{module_name}.erl")),
            atoms: Vec::new(),
            atom_map: HashMap::new(),
            imports: Vec::new(),
            import_map: HashMap::new(),
            exports: Vec::new(),
            locals: Vec::new(),
            label_to_func: HashMap::new(),
            strings: Vec::new(),
            literals: Vec::new(),
            literal_map: HashMap::new(),
            lambdas: Vec::new(),
            lambda_map: HashMap::new(),
            fnames: Vec::new(),
            fname_map: HashMap::new(),
            lines: Vec::new(),
            line_map: HashMap::new(),
            num_line_instrs: 0,
            // Match OTP 29 `beam_asm:reject_unsupported_versions/1`:
            // OTP 29 sets highest_opcode to at least `update_record/5` (181) so
            // OTP 29's beam_loader accepts the file even for small modules that
            // only use low-numbered opcodes.
            highest_opcode: 181,
        };
        // Atom 1 MUST be the module name.
        let mod_idx = dict.intern_atom(module_name)?;
        debug_assert_eq!(mod_idx, 1);

        // Filename 0 is implicit `<module>.erl`.
        let implicit_fname = format!("{module_name}.erl");
        dict.fnames.push(implicit_fname.clone());
        dict.fname_map.insert(implicit_fname, 0);

        Ok(dict)
    }

    pub fn intern_atom(&mut self, name: &str) -> Result<u32, BeamError> {
        if let Some(&idx) = self.atom_map.get(name) {
            return Ok(idx);
        }
        if name.len() > u16::MAX as usize {
            return Err(BeamError::AtomTooLong(name.to_string()));
        }
        let idx = (self.atoms.len() + 1) as u32;
        self.atoms.push(name.to_string());
        self.atom_map.insert(name.to_string(), idx);
        Ok(idx)
    }

    pub fn intern_import(&mut self, mfa: &Mfa) -> Result<u32, BeamError> {
        let m = self.intern_atom(&mfa.module)?;
        let f = self.intern_atom(&mfa.function)?;
        let key = (m, f, mfa.arity);
        if let Some(&idx) = self.import_map.get(&key) {
            return Ok(idx);
        }
        let idx = self.imports.len() as u32;
        self.imports.push(key);
        self.import_map.insert(key, idx);
        Ok(idx)
    }

    pub fn register_function(
        &mut self,
        name: &str,
        arity: u32,
        entry_label: u32,
        exported: bool,
    ) -> Result<(), BeamError> {
        let func_atom = self.intern_atom(name)?;
        self.label_to_func.insert(entry_label, (func_atom, arity));
        let entry = FuncEntry {
            func_atom,
            arity,
            entry_label,
        };
        if exported {
            self.exports.push(entry);
        } else {
            self.locals.push(entry);
        }
        Ok(())
    }

    pub fn intern_literal(&mut self, term: &EtfTerm) -> Result<u32, BeamError> {
        let bytes = term.to_etf_bytes()?;
        if let Some(&idx) = self.literal_map.get(&bytes) {
            return Ok(idx);
        }
        let idx = self.literals.len() as u32;
        self.literals.push(bytes.clone());
        self.literal_map.insert(bytes, idx);
        Ok(idx)
    }

    pub fn intern_lambda(&mut self, entry_label: u32, num_free: u32) -> u32 {
        if let Some(&idx) = self.lambda_map.get(&entry_label) {
            return idx;
        }
        let idx = self.lambdas.len() as u32;
        self.lambdas.push(LambdaEntry {
            entry_label,
            index: idx,
            num_free,
        });
        self.lambda_map.insert(entry_label, idx);
        idx
    }

    fn intern_fname(&mut self, fname: &str) -> Result<u32, BeamError> {
        if let Some(&idx) = self.fname_map.get(fname) {
            return Ok(idx);
        }
        if fname.len() > u16::MAX as usize {
            return Err(BeamError::FilenameTooLong(fname.to_string()));
        }
        let idx = self.fnames.len() as u32;
        self.fnames.push(fname.to_string());
        self.fname_map.insert(fname.to_string(), idx);
        Ok(idx)
    }

    pub fn intern_line(&mut self, loc: Option<&LineLocation>) -> Result<u32, BeamError> {
        self.num_line_instrs += 1;
        let Some(loc) = loc else {
            return Ok(0);
        };
        let fname = loc.file.as_deref().unwrap_or(&self.default_source).to_string();
        let fname_idx = self.intern_fname(&fname)?;
        let key = (fname_idx, loc.line);
        if let Some(&idx) = self.line_map.get(&key) {
            return Ok(idx);
        }
        let idx = (self.lines.len() + 1) as u32;
        self.lines.push(key);
        self.line_map.insert(key, idx);
        Ok(idx)
    }

    fn record_opcode(&mut self, opcode: u8) {
        if (opcode as u32) > self.highest_opcode {
            self.highest_opcode = opcode as u32;
        }
    }

    pub fn encode_reg(&self, reg: Reg, out: &mut Vec<u8>) {
        match reg {
            Reg::X(n) => encode_x(n, out),
            Reg::Y(n) => encode_y(n, out),
        }
    }

    pub fn encode_heap_need(&self, need: &HeapNeed, out: &mut Vec<u8>) {
        match need {
            HeapNeed::Words(w) => encode_u(*w as u64, out),
            HeapNeed::AllocList(items) => encode_ext_alloc_list(items, out),
        }
    }

    pub fn encode_operand(&mut self, operand: &Operand, out: &mut Vec<u8>) -> Result<(), BeamError> {
        match operand {
            Operand::X(n) => encode_x(*n, out),
            Operand::Y(n) => encode_y(*n, out),
            Operand::Atom(name) => {
                let idx = self.intern_atom(name)?;
                encode_a(idx, out);
            }
            Operand::Nil => encode_a(0, out),
            Operand::Int(n) => encode_i(*n, out),
            Operand::Float(f) => {
                let idx = self.intern_literal(&EtfTerm::Float(*f))?;
                encode_ext_literal(idx, out);
            }
            Operand::Binary(bytes) => {
                let idx = self.intern_literal(&EtfTerm::Binary(bytes.clone()))?;
                encode_ext_literal(idx, out);
            }
            Operand::Literal(term) => match term {
                EtfTerm::Nil => encode_a(0, out),
                EtfTerm::Atom(name) => {
                    let idx = self.intern_atom(name)?;
                    encode_a(idx, out);
                }
                EtfTerm::Integer(n) => encode_i(*n, out),
                other => {
                    let idx = self.intern_literal(other)?;
                    encode_ext_literal(idx, out);
                }
            },
            Operand::Label(lbl) => encode_f(*lbl, out),
            Operand::Unsigned(u) => encode_u(*u as u64, out),
            Operand::FloatReg(fr) => encode_ext_float_reg(*fr, out),
        }
        Ok(())
    }

    /// Assemble a single typed `Instruction` into `out`.
    pub fn encode_instruction(
        &mut self,
        instr: &Instruction,
        out: &mut Vec<u8>,
    ) -> Result<(), BeamError> {
        match instr {
            Instruction::Label(l) => {
                self.emit_op(op::LABEL, out);
                encode_u(*l as u64, out);
            }
            Instruction::FuncInfo {
                module,
                function,
                arity,
            } => {
                self.emit_op(op::FUNC_INFO, out);
                let m = self.intern_atom(module)?;
                let f = self.intern_atom(function)?;
                encode_a(m, out);
                encode_a(f, out);
                encode_u(*arity as u64, out);
            }
            Instruction::IntCodeEnd => {
                self.emit_op(op::INT_CODE_END, out);
            }
            Instruction::Line(loc) => {
                self.emit_op(op::LINE, out);
                let idx = self.intern_line(loc.as_ref())?;
                encode_u(idx as u64, out);
            }

            // Calls
            Instruction::Call { arity, label } => {
                self.emit_op(op::CALL, out);
                encode_u(*arity as u64, out);
                encode_f(*label, out);
            }
            Instruction::CallLast {
                arity,
                label,
                deallocate,
            } => {
                self.emit_op(op::CALL_LAST, out);
                encode_u(*arity as u64, out);
                encode_f(*label, out);
                encode_u(*deallocate as u64, out);
            }
            Instruction::CallOnly { arity, label } => {
                self.emit_op(op::CALL_ONLY, out);
                encode_u(*arity as u64, out);
                encode_f(*label, out);
            }
            Instruction::CallExt { arity, mfa } => {
                self.emit_op(op::CALL_EXT, out);
                let imp = self.intern_import(mfa)?;
                encode_u(*arity as u64, out);
                encode_u(imp as u64, out);
            }
            Instruction::CallExtLast {
                arity,
                mfa,
                deallocate,
            } => {
                self.emit_op(op::CALL_EXT_LAST, out);
                let imp = self.intern_import(mfa)?;
                encode_u(*arity as u64, out);
                encode_u(imp as u64, out);
                encode_u(*deallocate as u64, out);
            }
            Instruction::CallExtOnly { arity, mfa } => {
                self.emit_op(op::CALL_EXT_ONLY, out);
                let imp = self.intern_import(mfa)?;
                encode_u(*arity as u64, out);
                encode_u(imp as u64, out);
            }
            Instruction::Apply(arity) => {
                self.emit_op(op::APPLY, out);
                encode_u(*arity as u64, out);
            }
            Instruction::ApplyLast { arity, deallocate } => {
                self.emit_op(op::APPLY_LAST, out);
                encode_u(*arity as u64, out);
                encode_u(*deallocate as u64, out);
            }

            // BIFs
            Instruction::Bif0 { bif, dst } => {
                self.emit_op(op::BIF0, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 0))?;
                encode_u(imp as u64, out);
                self.encode_reg(*dst, out);
            }
            Instruction::Bif1 {
                fail,
                bif,
                arg,
                dst,
            } => {
                self.emit_op(op::BIF1, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 1))?;
                encode_f(*fail, out);
                encode_u(imp as u64, out);
                self.encode_operand(arg, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::Bif2 {
                fail,
                bif,
                arg1,
                arg2,
                dst,
            } => {
                self.emit_op(op::BIF2, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 2))?;
                encode_f(*fail, out);
                encode_u(imp as u64, out);
                self.encode_operand(arg1, out)?;
                self.encode_operand(arg2, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::Bif3 {
                fail,
                bif,
                arg1,
                arg2,
                arg3,
                dst,
            } => {
                self.emit_op(op::BIF3, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 3))?;
                encode_f(*fail, out);
                encode_u(imp as u64, out);
                self.encode_operand(arg1, out)?;
                self.encode_operand(arg2, out)?;
                self.encode_operand(arg3, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::GcBif1 {
                fail,
                live,
                bif,
                arg,
                dst,
            } => {
                self.emit_op(op::GC_BIF1, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 1))?;
                encode_f(*fail, out);
                encode_u(*live as u64, out);
                encode_u(imp as u64, out);
                self.encode_operand(arg, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::GcBif2 {
                fail,
                live,
                bif,
                arg1,
                arg2,
                dst,
            } => {
                self.emit_op(op::GC_BIF2, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 2))?;
                encode_f(*fail, out);
                encode_u(*live as u64, out);
                encode_u(imp as u64, out);
                self.encode_operand(arg1, out)?;
                self.encode_operand(arg2, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::GcBif3 {
                fail,
                live,
                bif,
                arg1,
                arg2,
                arg3,
                dst,
            } => {
                self.emit_op(op::GC_BIF3, out);
                let imp = self.intern_import(&Mfa::new("erlang", bif.clone(), 3))?;
                encode_f(*fail, out);
                encode_u(*live as u64, out);
                encode_u(imp as u64, out);
                self.encode_operand(arg1, out)?;
                self.encode_operand(arg2, out)?;
                self.encode_operand(arg3, out)?;
                self.encode_reg(*dst, out);
            }

            // Stack & Heap
            Instruction::Allocate { stack_need, live } => {
                self.emit_op(op::ALLOCATE, out);
                encode_u(*stack_need as u64, out);
                encode_u(*live as u64, out);
            }
            Instruction::AllocateHeap {
                stack_need,
                heap_need,
                live,
            } => {
                self.emit_op(op::ALLOCATE_HEAP, out);
                encode_u(*stack_need as u64, out);
                self.encode_heap_need(heap_need, out);
                encode_u(*live as u64, out);
            }
            Instruction::TestHeap { heap_need, live } => {
                self.emit_op(op::TEST_HEAP, out);
                self.encode_heap_need(heap_need, out);
                encode_u(*live as u64, out);
            }
            Instruction::InitYregs(yregs) => {
                self.emit_op(op::INIT_YREGS, out);
                encode_ext_list_header(yregs.len(), out);
                for &y in yregs {
                    encode_y(y, out);
                }
            }
            Instruction::Trim { n, remaining } => {
                self.emit_op(op::TRIM, out);
                encode_u(*n as u64, out);
                encode_u(*remaining as u64, out);
            }
            Instruction::Deallocate(n) => {
                self.emit_op(op::DEALLOCATE, out);
                encode_u(*n as u64, out);
            }
            Instruction::Return => {
                self.emit_op(op::RETURN, out);
            }

            // Data movement & send
            Instruction::Move { src, dst } => {
                self.emit_op(op::MOVE, out);
                self.encode_operand(src, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::Swap { a, b } => {
                self.emit_op(op::SWAP, out);
                self.encode_reg(*a, out);
                self.encode_reg(*b, out);
            }
            Instruction::Send => {
                self.emit_op(op::SEND, out);
            }

            // Comparisons & type tests
            Instruction::IsLt { fail, a, b } => self.encode_cmp(op::IS_LT, *fail, a, b, out)?,
            Instruction::IsGe { fail, a, b } => self.encode_cmp(op::IS_GE, *fail, a, b, out)?,
            Instruction::IsEq { fail, a, b } => self.encode_cmp(op::IS_EQ, *fail, a, b, out)?,
            Instruction::IsNe { fail, a, b } => self.encode_cmp(op::IS_NE, *fail, a, b, out)?,
            Instruction::IsEqExact { fail, a, b } => {
                self.encode_cmp(op::IS_EQ_EXACT, *fail, a, b, out)?
            }
            Instruction::IsNeExact { fail, a, b } => {
                self.encode_cmp(op::IS_NE_EXACT, *fail, a, b, out)?
            }
            Instruction::IsInteger { fail, src } => {
                self.encode_type_test(op::IS_INTEGER, *fail, src, out)?
            }
            Instruction::IsFloat { fail, src } => {
                self.encode_type_test(op::IS_FLOAT, *fail, src, out)?
            }
            Instruction::IsNumber { fail, src } => {
                self.encode_type_test(op::IS_NUMBER, *fail, src, out)?
            }
            Instruction::IsAtom { fail, src } => {
                self.encode_type_test(op::IS_ATOM, *fail, src, out)?
            }
            Instruction::IsPid { fail, src } => {
                self.encode_type_test(op::IS_PID, *fail, src, out)?
            }
            Instruction::IsReference { fail, src } => {
                self.encode_type_test(op::IS_REFERENCE, *fail, src, out)?
            }
            Instruction::IsPort { fail, src } => {
                self.encode_type_test(op::IS_PORT, *fail, src, out)?
            }
            Instruction::IsNil { fail, src } => {
                self.encode_type_test(op::IS_NIL, *fail, src, out)?
            }
            Instruction::IsBinary { fail, src } => {
                self.encode_type_test(op::IS_BINARY, *fail, src, out)?
            }
            Instruction::IsBitstr { fail, src } => {
                self.encode_type_test(op::IS_BITSTR, *fail, src, out)?
            }
            Instruction::IsList { fail, src } => {
                self.encode_type_test(op::IS_LIST, *fail, src, out)?
            }
            Instruction::IsNonemptyList { fail, src } => {
                self.encode_type_test(op::IS_NONEMPTY_LIST, *fail, src, out)?
            }
            Instruction::IsTuple { fail, src } => {
                self.encode_type_test(op::IS_TUPLE, *fail, src, out)?
            }
            Instruction::IsBoolean { fail, src } => {
                self.encode_type_test(op::IS_BOOLEAN, *fail, src, out)?
            }
            Instruction::IsFunction { fail, src } => {
                self.encode_type_test(op::IS_FUNCTION, *fail, src, out)?
            }
            Instruction::IsFunction2 { fail, src, arity } => {
                self.emit_op(op::IS_FUNCTION2, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                self.encode_operand(arity, out)?;
            }
            Instruction::IsMap { fail, src } => {
                self.encode_type_test(op::IS_MAP, *fail, src, out)?
            }
            Instruction::TestArity { fail, src, arity } => {
                self.emit_op(op::TEST_ARITY, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                encode_u(*arity as u64, out);
            }
            Instruction::IsTaggedTuple {
                fail,
                src,
                arity,
                tag,
            } => {
                self.emit_op(op::IS_TAGGED_TUPLE, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                encode_u(*arity as u64, out);
                let atom_idx = self.intern_atom(tag)?;
                encode_a(atom_idx, out);
            }

            // Control flow
            Instruction::Jump(label) => {
                self.emit_op(op::JUMP, out);
                encode_f(*label, out);
            }
            Instruction::SelectVal { src, fail, pairs } => {
                self.emit_op(op::SELECT_VAL, out);
                self.encode_operand(src, out)?;
                encode_f(*fail, out);
                encode_ext_list_header(pairs.len() * 2, out);
                for (val, lbl) in pairs {
                    self.encode_operand(val, out)?;
                    encode_f(*lbl, out);
                }
            }
            Instruction::SelectTupleArity { src, fail, pairs } => {
                self.emit_op(op::SELECT_TUPLE_ARITY, out);
                self.encode_operand(src, out)?;
                encode_f(*fail, out);
                encode_ext_list_header(pairs.len() * 2, out);
                for (arity, lbl) in pairs {
                    encode_u(*arity as u64, out);
                    encode_f(*lbl, out);
                }
            }

            // Tuples & Lists
            Instruction::PutTuple2 { dst, elements } => {
                self.emit_op(op::PUT_TUPLE2, out);
                self.encode_reg(*dst, out);
                encode_ext_list_header(elements.len(), out);
                for el in elements {
                    self.encode_operand(el, out)?;
                }
            }
            Instruction::GetTupleElement { src, index, dst } => {
                self.emit_op(op::GET_TUPLE_ELEMENT, out);
                self.encode_operand(src, out)?;
                encode_u(*index as u64, out);
                self.encode_reg(*dst, out);
            }
            Instruction::PutList { head, tail, dst } => {
                self.emit_op(op::PUT_LIST, out);
                self.encode_operand(head, out)?;
                self.encode_operand(tail, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::GetList { src, head, tail } => {
                self.emit_op(op::GET_LIST, out);
                self.encode_operand(src, out)?;
                self.encode_reg(*head, out);
                self.encode_reg(*tail, out);
            }
            Instruction::GetHd { src, dst } => {
                self.emit_op(op::GET_HD, out);
                self.encode_operand(src, out)?;
                self.encode_reg(*dst, out);
            }
            Instruction::GetTl { src, dst } => {
                self.emit_op(op::GET_TL, out);
                self.encode_operand(src, out)?;
                self.encode_reg(*dst, out);
            }

            // Maps
            Instruction::PutMapAssoc {
                fail,
                src,
                dst,
                live,
                pairs,
            } => {
                self.emit_op(op::PUT_MAP_ASSOC, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                self.encode_reg(*dst, out);
                encode_u(*live as u64, out);
                encode_ext_list_header(pairs.len() * 2, out);
                for (k, v) in pairs {
                    self.encode_operand(k, out)?;
                    self.encode_operand(v, out)?;
                }
            }
            Instruction::PutMapExact {
                fail,
                src,
                dst,
                live,
                pairs,
            } => {
                self.emit_op(op::PUT_MAP_EXACT, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                self.encode_reg(*dst, out);
                encode_u(*live as u64, out);
                encode_ext_list_header(pairs.len() * 2, out);
                for (k, v) in pairs {
                    self.encode_operand(k, out)?;
                    self.encode_operand(v, out)?;
                }
            }
            Instruction::GetMapElements { fail, src, pairs } => {
                self.emit_op(op::GET_MAP_ELEMENTS, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                encode_ext_list_header(pairs.len() * 2, out);
                for (k, dst) in pairs {
                    self.encode_operand(k, out)?;
                    self.encode_reg(*dst, out);
                }
            }
            Instruction::HasMapFields { fail, src, keys } => {
                self.emit_op(op::HAS_MAP_FIELDS, out);
                encode_f(*fail, out);
                self.encode_operand(src, out)?;
                encode_ext_list_header(keys.len(), out);
                for k in keys {
                    self.encode_operand(k, out)?;
                }
            }

            // Closures / Funs
            Instruction::MakeFun3 {
                entry_label,
                dst,
                env,
            } => {
                self.emit_op(op::MAKE_FUN3, out);
                let fun_idx = self.intern_lambda(*entry_label, env.len() as u32);
                encode_u(fun_idx as u64, out);
                self.encode_reg(*dst, out);
                encode_ext_list_header(env.len(), out);
                for cap in env {
                    self.encode_operand(cap, out)?;
                }
            }
            Instruction::CallFun { arity } => {
                self.emit_op(op::CALL_FUN, out);
                encode_u(*arity as u64, out);
            }
            Instruction::CallFun2 { tag, arity, func } => {
                self.emit_op(op::CALL_FUN2, out);
                match tag {
                    CallFunTag::Unsafe => {
                        let a = self.intern_atom("unsafe")?;
                        encode_a(a, out);
                    }
                    CallFunTag::Safe => {
                        let a = self.intern_atom("safe")?;
                        encode_a(a, out);
                    }
                    CallFunTag::LocalEntry {
                        entry_label,
                        num_free,
                    } => {
                        let fun_idx = self.intern_lambda(*entry_label, *num_free);
                        encode_u(fun_idx as u64, out);
                    }
                }
                encode_u(*arity as u64, out);
                self.encode_reg(*func, out);
            }

            // Exceptions
            Instruction::Try { y_reg, fail } => {
                self.emit_op(op::TRY, out);
                encode_y(*y_reg, out);
                encode_f(*fail, out);
            }
            Instruction::TryEnd { y_reg } => {
                self.emit_op(op::TRY_END, out);
                encode_y(*y_reg, out);
            }
            Instruction::TryCase { y_reg } => {
                self.emit_op(op::TRY_CASE, out);
                encode_y(*y_reg, out);
            }
            Instruction::TryCaseEnd { src } => {
                self.emit_op(op::TRY_CASE_END, out);
                self.encode_operand(src, out)?;
            }
            Instruction::Raise { stacktrace, reason } => {
                self.emit_op(op::RAISE, out);
                self.encode_operand(stacktrace, out)?;
                self.encode_operand(reason, out)?;
            }
            Instruction::BuildStacktrace => {
                self.emit_op(op::BUILD_STACKTRACE, out);
            }
            Instruction::RawRaise => {
                self.emit_op(op::RAW_RAISE, out);
            }
            Instruction::Catch { y_reg, fail } => {
                self.emit_op(op::CATCH, out);
                encode_y(*y_reg, out);
                encode_f(*fail, out);
            }
            Instruction::CatchEnd { y_reg } => {
                self.emit_op(op::CATCH_END, out);
                encode_y(*y_reg, out);
            }
            Instruction::Badmatch(src) => {
                self.emit_op(op::BADMATCH, out);
                self.encode_operand(src, out)?;
            }
            Instruction::IfEnd => {
                self.emit_op(op::IF_END, out);
            }
            Instruction::CaseEnd(src) => {
                self.emit_op(op::CASE_END, out);
                self.encode_operand(src, out)?;
            }

            // Process receive
            Instruction::LoopRec { fail, dst } => {
                self.emit_op(op::LOOP_REC, out);
                encode_f(*fail, out);
                self.encode_reg(*dst, out);
            }
            Instruction::LoopRecEnd(label) => {
                self.emit_op(op::LOOP_REC_END, out);
                encode_f(*label, out);
            }
            Instruction::Wait(label) => {
                self.emit_op(op::WAIT, out);
                encode_f(*label, out);
            }
            Instruction::WaitTimeout { fail, timeout } => {
                self.emit_op(op::WAIT_TIMEOUT, out);
                encode_f(*fail, out);
                self.encode_operand(timeout, out)?;
            }
            Instruction::RemoveMessage => {
                self.emit_op(op::REMOVE_MESSAGE, out);
            }
            Instruction::Timeout => {
                self.emit_op(op::TIMEOUT, out);
            }
            Instruction::RecvMarkerReserve(dst) => {
                self.emit_op(op::RECV_MARKER_RESERVE, out);
                self.encode_reg(*dst, out);
            }
            Instruction::RecvMarkerBind { marker, reference } => {
                self.emit_op(op::RECV_MARKER_BIND, out);
                self.encode_reg(*marker, out);
                self.encode_reg(*reference, out);
            }
            Instruction::RecvMarkerClear(reg) => {
                self.emit_op(op::RECV_MARKER_CLEAR, out);
                self.encode_reg(*reg, out);
            }
            Instruction::RecvMarkerUse(reg) => {
                self.emit_op(op::RECV_MARKER_USE, out);
                self.encode_reg(*reg, out);
            }

            // Module hooks
            Instruction::OnLoad => {
                self.emit_op(op::ON_LOAD, out);
            }
        }
        Ok(())
    }

    fn emit_op(&mut self, opcode: u8, out: &mut Vec<u8>) {
        self.record_opcode(opcode);
        out.push(opcode);
    }

    fn encode_cmp(
        &mut self,
        opcode: u8,
        fail: u32,
        a: &Operand,
        b: &Operand,
        out: &mut Vec<u8>,
    ) -> Result<(), BeamError> {
        self.emit_op(opcode, out);
        encode_f(fail, out);
        self.encode_operand(a, out)?;
        self.encode_operand(b, out)?;
        Ok(())
    }

    fn encode_type_test(
        &mut self,
        opcode: u8,
        fail: u32,
        src: &Operand,
        out: &mut Vec<u8>,
    ) -> Result<(), BeamError> {
        self.emit_op(opcode, out);
        encode_f(fail, out);
        self.encode_operand(src, out)?;
        Ok(())
    }

    // --- Chunk builders ---

    /// Build `AtU8` payload using OTP 28/29 negative-count compact length format.
    pub fn build_atom_chunk_payload(&self) -> Vec<u8> {
        let mut out = Vec::new();
        let neg_count = -(self.atoms.len() as i32);
        out.extend_from_slice(&neg_count.to_be_bytes());
        for atom in &self.atoms {
            let bytes = atom.as_bytes();
            encode_unsigned(TAG_U, bytes.len() as u64, &mut out);
            out.extend_from_slice(bytes);
        }
        out
    }

    /// Build `Code` payload: 20-byte header + assembled instructions.
    pub fn build_code_chunk_payload(
        &self,
        code: &[u8],
        num_labels: u32,
        num_funcs: u32,
    ) -> Vec<u8> {
        let mut out = Vec::with_capacity(20 + code.len());
        out.extend_from_slice(&16u32.to_be_bytes()); // sub_size = 16
        out.extend_from_slice(&BEAM_FORMAT_NUMBER.to_be_bytes()); // instruction_set = 0
        out.extend_from_slice(&self.highest_opcode.to_be_bytes()); // opcode_max
        out.extend_from_slice(&num_labels.to_be_bytes()); // label_count (max_label + 1)
        out.extend_from_slice(&num_funcs.to_be_bytes()); // function_count
        out.extend_from_slice(code);
        out
    }

    pub fn build_string_chunk_payload(&self) -> Vec<u8> {
        self.strings.clone()
    }

    pub fn build_import_chunk_payload(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(4 + self.imports.len() * 12);
        out.extend_from_slice(&(self.imports.len() as u32).to_be_bytes());
        for &(m, f, a) in &self.imports {
            out.extend_from_slice(&m.to_be_bytes());
            out.extend_from_slice(&f.to_be_bytes());
            out.extend_from_slice(&a.to_be_bytes());
        }
        out
    }

    pub fn build_export_chunk_payload(&self) -> Vec<u8> {
        build_func_table(&self.exports)
    }

    pub fn build_local_chunk_payload(&self) -> Vec<u8> {
        build_func_table(&self.locals)
    }

    /// Build `FunT` payload (returns `None` if module has no lambdas).
    /// `old_uniq` is initialized to 0 here and patched with the module MD5 by the writer.
    pub fn build_fun_chunk_payload(&self) -> Result<Option<Vec<u8>>, BeamError> {
        if self.lambdas.is_empty() {
            return Ok(None);
        }
        let mut out = Vec::with_capacity(4 + self.lambdas.len() * 24);
        out.extend_from_slice(&(self.lambdas.len() as u32).to_be_bytes());
        for lam in &self.lambdas {
            let &(func_atom, total_arity) = self
                .label_to_func
                .get(&lam.entry_label)
                .ok_or(BeamError::UnknownLambdaTarget(lam.entry_label))?;
            out.extend_from_slice(&func_atom.to_be_bytes());
            out.extend_from_slice(&total_arity.to_be_bytes());
            out.extend_from_slice(&lam.entry_label.to_be_bytes());
            out.extend_from_slice(&lam.index.to_be_bytes());
            out.extend_from_slice(&lam.num_free.to_be_bytes());
            out.extend_from_slice(&0u32.to_be_bytes()); // old_uniq placeholder
        }
        Ok(Some(out))
    }

    /// Build `LitT` payload (returns `None` if module has no literals).
    pub fn build_literal_chunk_payload(&self, compress: bool) -> Result<Option<Vec<u8>>, BeamError> {
        if self.literals.is_empty() {
            return Ok(None);
        }
        let mut table = Vec::new();
        table.extend_from_slice(&(self.literals.len() as u32).to_be_bytes());
        for lit_bytes in &self.literals {
            table.extend_from_slice(&(lit_bytes.len() as u32).to_be_bytes());
            table.extend_from_slice(lit_bytes);
        }

        let mut payload = Vec::new();
        if compress {
            let compressed = zlib_compress(&table)?;
            payload.extend_from_slice(&(table.len() as u32).to_be_bytes());
            payload.extend_from_slice(&compressed);
        } else {
            // OTP 28/29 uncompressed format: leading 0 word followed by raw literal table.
            payload.extend_from_slice(&0u32.to_be_bytes());
            payload.extend_from_slice(&table);
        }
        Ok(Some(payload))
    }

    /// Build `Line` chunk payload matching OTP 29 `beam_asm:build_line_table/2`.
    pub fn build_line_chunk_payload(&self) -> Vec<u8> {
        let mut out = Vec::new();
        let version: u32 = 0;
        let flags: u32 = 0;
        let num_line_instrs = self.num_line_instrs;
        let num_lines = self.lines.len() as u32;
        let num_fnames = (self.fnames.len().saturating_sub(1)) as u32;

        out.extend_from_slice(&version.to_be_bytes());
        out.extend_from_slice(&flags.to_be_bytes());
        out.extend_from_slice(&num_line_instrs.to_be_bytes());
        out.extend_from_slice(&num_lines.to_be_bytes());
        out.extend_from_slice(&num_fnames.to_be_bytes());

        // Encode line items: start with prev_fname = 0.
        let mut prev_fname: u32 = 0;
        for &(fname_idx, line_num) in &self.lines {
            if fname_idx != prev_fname {
                encode_unsigned(TAG_A, fname_idx as u64, &mut out);
                prev_fname = fname_idx;
            }
            encode_unsigned(TAG_I, line_num as u64, &mut out);
        }

        // Encode extra filenames (skipping implicit filename 0).
        for fname in self.fnames.iter().skip(1) {
            let bytes = fname.as_bytes();
            out.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
            out.extend_from_slice(bytes);
        }
        out
    }

    pub fn default_source(&self) -> &str {
        &self.default_source
    }
}

fn build_func_table(entries: &[FuncEntry]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + entries.len() * 12);
    out.extend_from_slice(&(entries.len() as u32).to_be_bytes());
    for e in entries {
        out.extend_from_slice(&e.func_atom.to_be_bytes());
        out.extend_from_slice(&e.arity.to_be_bytes());
        out.extend_from_slice(&e.entry_label.to_be_bytes());
    }
    out
}
