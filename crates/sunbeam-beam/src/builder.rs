//! High-level ergonomic `BeamModuleBuilder` and `BeamFuncBuilder` APIs for
//! constructing OTP 29 BEAM modules directly from Rust.

use std::collections::HashSet;
use std::path::Path;

use crate::chunks::BeamDict;
use crate::compact::AllocItem;
use crate::error::BeamError;
use crate::opcodes::{CallFunTag, HeapNeed, Instruction, LineLocation, Mfa, Operand, Reg};
use crate::writer::write_beam_file;

/// Handle returned by [`BeamModuleBuilder::declare_function`] so functions can
/// reference each other's entry labels (for local calls and `make_fun3` closures)
/// before their bodies are emitted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FuncDecl {
    pub name: String,
    pub arity: u32,
    pub exported: bool,
    pub func_info_label: u32,
    pub entry_label: u32,
}

#[derive(Debug, Clone)]
struct BuiltFunction {
    name: String,
    arity: u32,
    exported: bool,
    entry_label: u32,
    instructions: Vec<Instruction>,
}

/// High-level builder for a single BEAM module (`.beam` binary).
#[derive(Debug, Clone)]
pub struct BeamModuleBuilder {
    module_name: String,
    source_file: Option<String>,
    compress_literals: bool,
    auto_module_info: bool,
    next_label: u32,
    functions: Vec<BuiltFunction>,
    defined_sigs: HashSet<(String, u32)>,
}

impl BeamModuleBuilder {
    /// Create a new BEAM module builder for the given Erlang module atom name.
    pub fn new(module_name: impl Into<String>) -> Self {
        Self {
            module_name: module_name.into(),
            source_file: None,
            compress_literals: true,
            auto_module_info: true,
            next_label: 1, // Label 0 is reserved for `{f, 0}`.
            functions: Vec::new(),
            defined_sigs: HashSet::new(),
        }
    }

    /// Set the default source file path recorded in `Line` and `CInf` chunks.
    pub fn with_source_file(mut self, source: impl Into<String>) -> Self {
        self.source_file = Some(source.into());
        self
    }

    /// Control whether `LitT` uses zlib compression (`true` by default) or
    /// OTP 28/29 uncompressed `LitT` (`false`).
    pub fn with_compress_literals(mut self, compress: bool) -> Self {
        self.compress_literals = compress;
        self
    }

    /// Control whether standard `module_info/0` and `module_info/1` exports are
    /// automatically synthesized on [`Self::build`] if not explicitly defined.
    /// Enabled (`true`) by default.
    pub fn with_auto_module_info(mut self, enabled: bool) -> Self {
        self.auto_module_info = enabled;
        self
    }

    /// Return the Erlang module atom name.
    pub fn module_name(&self) -> &str {
        &self.module_name
    }

    /// Allocate a fresh 1-based BEAM label unique within this module.
    pub fn alloc_label(&mut self) -> u32 {
        let lbl = self.next_label;
        self.next_label += 1;
        lbl
    }

    /// Pre-declare a function, allocating its `func_info_label` and `entry_label`
    /// without starting its body yet. Pass the returned [`FuncDecl`] to
    /// [`Self::define_function`] later.
    pub fn declare_function(
        &mut self,
        name: impl Into<String>,
        arity: u32,
        exported: bool,
    ) -> FuncDecl {
        let func_info_label = self.alloc_label();
        let entry_label = self.alloc_label();
        FuncDecl {
            name: name.into(),
            arity,
            exported,
            func_info_label,
            entry_label,
        }
    }

    /// Start emitting instructions for a pre-declared function.
    /// Automatically emits the standard function header:
    /// `label(func_info_label)`, optional `line`, `func_info(Mod, Name, Arity)`, `label(entry_label)`.
    pub fn define_function(&mut self, decl: &FuncDecl) -> BeamFuncBuilder<'_> {
        let module_name = self.module_name.clone();
        let mut instrs = Vec::with_capacity(16);
        instrs.push(Instruction::Label(decl.func_info_label));
        instrs.push(Instruction::FuncInfo {
            module: module_name,
            function: decl.name.clone(),
            arity: decl.arity,
        });
        instrs.push(Instruction::Label(decl.entry_label));
        BeamFuncBuilder {
            module: self,
            name: decl.name.clone(),
            arity: decl.arity,
            exported: decl.exported,
            func_info_label: decl.func_info_label,
            entry_label: decl.entry_label,
            instructions: instrs,
        }
    }

    /// Start emitting instructions for a pre-declared function with an explicit
    /// source line attached to `func_info` (for clean stacktraces).
    pub fn define_function_at_line(&mut self, decl: &FuncDecl, line: u32) -> BeamFuncBuilder<'_> {
        let module_name = self.module_name.clone();
        let mut instrs = Vec::with_capacity(16);
        instrs.push(Instruction::Label(decl.func_info_label));
        instrs.push(Instruction::Line(Some(LineLocation { file: None, line })));
        instrs.push(Instruction::FuncInfo {
            module: module_name,
            function: decl.name.clone(),
            arity: decl.arity,
        });
        instrs.push(Instruction::Label(decl.entry_label));
        BeamFuncBuilder {
            module: self,
            name: decl.name.clone(),
            arity: decl.arity,
            exported: decl.exported,
            func_info_label: decl.func_info_label,
            entry_label: decl.entry_label,
            instructions: instrs,
        }
    }

    /// Declare and immediately begin emitting a function.
    pub fn begin_function(
        &mut self,
        name: impl Into<String>,
        arity: u32,
        exported: bool,
    ) -> BeamFuncBuilder<'_> {
        let decl = self.declare_function(name, arity, exported);
        self.define_function(&decl)
    }

    /// Declare and immediately begin emitting a function with a source line annotation.
    pub fn begin_function_at_line(
        &mut self,
        name: impl Into<String>,
        arity: u32,
        exported: bool,
        line: u32,
    ) -> BeamFuncBuilder<'_> {
        let decl = self.declare_function(name, arity, exported);
        self.define_function_at_line(&decl, line)
    }

    fn push_function(&mut self, func: BuiltFunction) {
        self.defined_sigs.insert((func.name.clone(), func.arity));
        self.functions.push(func);
    }

    /// Synthesize standard Erlang `module_info/0` and `module_info/1` if absent.
    fn maybe_add_module_info(&mut self) {
        if !self.auto_module_info {
            return;
        }
        let mod_name = self.module_name.clone();
        if !self.defined_sigs.contains(&("module_info".to_string(), 0)) {
            let mut f = self.begin_function("module_info", 0, true);
            f.move_op(Operand::atom(mod_name.clone()), Reg::X(0));
            f.call_ext_only("erlang", "get_module_info", 1);
            f.finish();
        }
        if !self.defined_sigs.contains(&("module_info".to_string(), 1)) {
            let mut f = self.begin_function("module_info", 1, true);
            f.move_op(Operand::X(0), Reg::X(1));
            f.move_op(Operand::atom(mod_name), Reg::X(0));
            f.call_ext_only("erlang", "get_module_info", 2);
            f.finish();
        }
    }

    /// Assemble and serialize this module into a complete OTP 29 `.beam` binary.
    pub fn build(mut self) -> Result<Vec<u8>, BeamError> {
        self.maybe_add_module_info();

        // Check for duplicate function definitions.
        let mut seen = HashSet::new();
        for f in &self.functions {
            if !seen.insert((f.name.clone(), f.arity)) {
                return Err(BeamError::DuplicateFunction {
                    name: f.name.clone(),
                    arity: f.arity,
                });
            }
        }

        let mut dict = BeamDict::new(&self.module_name, self.source_file.as_deref())?;

        // Register all functions upfront so export/local tables and FunT target
        // lookup work regardless of function ordering.
        for f in &self.functions {
            dict.register_function(&f.name, f.arity, f.entry_label, f.exported)?;
        }

        // Encode all function instructions in order, followed by `int_code_end`.
        let mut code = Vec::new();
        for f in &self.functions {
            for instr in &f.instructions {
                dict.encode_instruction(instr, &mut code)?;
            }
        }
        dict.encode_instruction(&Instruction::IntCodeEnd, &mut code)?;

        let num_labels = self.next_label; // max_label + 1
        let num_funcs = self.functions.len() as u32;
        write_beam_file(&dict, &code, num_labels, num_funcs, self.compress_literals)
    }

    /// Assemble and write this `.beam` binary directly to `path`.
    pub fn write_to_file(self, path: impl AsRef<Path>) -> Result<(), BeamError> {
        let bytes = self.build()?;
        std::fs::write(path, bytes)?;
        Ok(())
    }
}

/// High-level builder for a single function within a [`BeamModuleBuilder`].
pub struct BeamFuncBuilder<'a> {
    module: &'a mut BeamModuleBuilder,
    name: String,
    arity: u32,
    exported: bool,
    func_info_label: u32,
    entry_label: u32,
    instructions: Vec<Instruction>,
}

impl<'a> BeamFuncBuilder<'a> {
    /// Entry label of this function (target for `call`/`call_last`/`call_only`/`make_fun3`).
    pub fn entry_label(&self) -> u32 {
        self.entry_label
    }

    /// Label immediately preceding `func_info` (used on clause match failure).
    pub fn func_info_label(&self) -> u32 {
        self.func_info_label
    }

    /// Allocate a fresh label from the enclosing module.
    pub fn new_label(&mut self) -> u32 {
        self.module.alloc_label()
    }

    /// Append a raw [`Instruction`].
    pub fn emit(&mut self, instr: Instruction) -> &mut Self {
        self.instructions.push(instr);
        self
    }

    /// Append multiple instructions.
    pub fn emit_all(&mut self, instrs: impl IntoIterator<Item = Instruction>) -> &mut Self {
        self.instructions.extend(instrs);
        self
    }

    /// Emit `label(L)`.
    pub fn label(&mut self, l: u32) -> &mut Self {
        self.emit(Instruction::Label(l))
    }

    /// Emit `line` pointing to `line` in the module's default source file.
    pub fn line(&mut self, line: u32) -> &mut Self {
        self.emit(Instruction::Line(Some(LineLocation { file: None, line })))
    }

    /// Emit `line` pointing to `line` in a specific source file.
    pub fn line_in_file(&mut self, file: impl Into<String>, line: u32) -> &mut Self {
        self.emit(Instruction::Line(Some(LineLocation {
            file: Some(file.into()),
            line,
        })))
    }

    /// Emit `line(0)` (no location).
    pub fn line_none(&mut self) -> &mut Self {
        self.emit(Instruction::Line(None))
    }

    // --- Calls ---

    pub fn call(&mut self, arity: u32, entry_label: u32) -> &mut Self {
        self.emit(Instruction::Call {
            arity,
            label: entry_label,
        })
    }

    pub fn call_last(&mut self, arity: u32, entry_label: u32, deallocate: u32) -> &mut Self {
        self.emit(Instruction::CallLast {
            arity,
            label: entry_label,
            deallocate,
        })
    }

    pub fn call_only(&mut self, arity: u32, entry_label: u32) -> &mut Self {
        self.emit(Instruction::CallOnly {
            arity,
            label: entry_label,
        })
    }

    pub fn call_ext(
        &mut self,
        module: impl Into<String>,
        function: impl Into<String>,
        arity: u32,
    ) -> &mut Self {
        self.emit(Instruction::CallExt {
            arity,
            mfa: Mfa::new(module, function, arity),
        })
    }

    pub fn call_ext_last(
        &mut self,
        module: impl Into<String>,
        function: impl Into<String>,
        arity: u32,
        deallocate: u32,
    ) -> &mut Self {
        self.emit(Instruction::CallExtLast {
            arity,
            mfa: Mfa::new(module, function, arity),
            deallocate,
        })
    }

    pub fn call_ext_only(
        &mut self,
        module: impl Into<String>,
        function: impl Into<String>,
        arity: u32,
    ) -> &mut Self {
        self.emit(Instruction::CallExtOnly {
            arity,
            mfa: Mfa::new(module, function, arity),
        })
    }

    pub fn apply(&mut self, arity: u32) -> &mut Self {
        self.emit(Instruction::Apply(arity))
    }

    pub fn apply_last(&mut self, arity: u32, deallocate: u32) -> &mut Self {
        self.emit(Instruction::ApplyLast { arity, deallocate })
    }

    // --- BIFs ---

    pub fn bif0(&mut self, bif: impl Into<String>, dst: Reg) -> &mut Self {
        self.emit(Instruction::Bif0 {
            bif: bif.into(),
            dst,
        })
    }

    pub fn bif1(&mut self, fail: u32, bif: impl Into<String>, arg: Operand, dst: Reg) -> &mut Self {
        self.emit(Instruction::Bif1 {
            fail,
            bif: bif.into(),
            arg,
            dst,
        })
    }

    pub fn bif2(
        &mut self,
        fail: u32,
        bif: impl Into<String>,
        arg1: Operand,
        arg2: Operand,
        dst: Reg,
    ) -> &mut Self {
        self.emit(Instruction::Bif2 {
            fail,
            bif: bif.into(),
            arg1,
            arg2,
            dst,
        })
    }

    pub fn bif3(
        &mut self,
        fail: u32,
        bif: impl Into<String>,
        arg1: Operand,
        arg2: Operand,
        arg3: Operand,
        dst: Reg,
    ) -> &mut Self {
        self.emit(Instruction::Bif3 {
            fail,
            bif: bif.into(),
            arg1,
            arg2,
            arg3,
            dst,
        })
    }

    pub fn gc_bif1(
        &mut self,
        fail: u32,
        live: u32,
        bif: impl Into<String>,
        arg: Operand,
        dst: Reg,
    ) -> &mut Self {
        self.emit(Instruction::GcBif1 {
            fail,
            live,
            bif: bif.into(),
            arg,
            dst,
        })
    }

    pub fn gc_bif2(
        &mut self,
        fail: u32,
        live: u32,
        bif: impl Into<String>,
        arg1: Operand,
        arg2: Operand,
        dst: Reg,
    ) -> &mut Self {
        self.emit(Instruction::GcBif2 {
            fail,
            live,
            bif: bif.into(),
            arg1,
            arg2,
            dst,
        })
    }

    pub fn gc_bif3(
        &mut self,
        fail: u32,
        live: u32,
        bif: impl Into<String>,
        arg1: Operand,
        arg2: Operand,
        arg3: Operand,
        dst: Reg,
    ) -> &mut Self {
        self.emit(Instruction::GcBif3 {
            fail,
            live,
            bif: bif.into(),
            arg1,
            arg2,
            arg3,
            dst,
        })
    }

    // --- Stack & Heap ---

    pub fn allocate(&mut self, stack_need: u32, live: u32) -> &mut Self {
        self.emit(Instruction::Allocate { stack_need, live })
    }

    pub fn allocate_heap(
        &mut self,
        stack_need: u32,
        heap_need: impl Into<HeapNeed>,
        live: u32,
    ) -> &mut Self {
        self.emit(Instruction::AllocateHeap {
            stack_need,
            heap_need: heap_need.into(),
            live,
        })
    }

    pub fn test_heap(&mut self, words: u32, live: u32) -> &mut Self {
        self.emit(Instruction::TestHeap {
            heap_need: HeapNeed::Words(words),
            live,
        })
    }

    pub fn test_heap_alloc(&mut self, items: Vec<AllocItem>, live: u32) -> &mut Self {
        self.emit(Instruction::TestHeap {
            heap_need: HeapNeed::AllocList(items),
            live,
        })
    }

    pub fn init_yregs(&mut self, yregs: &[u32]) -> &mut Self {
        self.emit(Instruction::InitYregs(yregs.to_vec()))
    }

    pub fn trim(&mut self, n: u32, remaining: u32) -> &mut Self {
        self.emit(Instruction::Trim { n, remaining })
    }

    pub fn deallocate(&mut self, n: u32) -> &mut Self {
        self.emit(Instruction::Deallocate(n))
    }

    pub fn ret(&mut self) -> &mut Self {
        self.emit(Instruction::Return)
    }

    // --- Data movement & messaging ---

    pub fn move_op(&mut self, src: Operand, dst: Reg) -> &mut Self {
        self.emit(Instruction::Move { src, dst })
    }

    pub fn swap(&mut self, a: Reg, b: Reg) -> &mut Self {
        self.emit(Instruction::Swap { a, b })
    }

    pub fn send(&mut self) -> &mut Self {
        self.emit(Instruction::Send)
    }

    // --- Comparisons & type guards ---

    pub fn is_lt(&mut self, fail: u32, a: Operand, b: Operand) -> &mut Self {
        self.emit(Instruction::IsLt { fail, a, b })
    }

    pub fn is_ge(&mut self, fail: u32, a: Operand, b: Operand) -> &mut Self {
        self.emit(Instruction::IsGe { fail, a, b })
    }

    pub fn is_eq(&mut self, fail: u32, a: Operand, b: Operand) -> &mut Self {
        self.emit(Instruction::IsEq { fail, a, b })
    }

    pub fn is_ne(&mut self, fail: u32, a: Operand, b: Operand) -> &mut Self {
        self.emit(Instruction::IsNe { fail, a, b })
    }

    pub fn is_eq_exact(&mut self, fail: u32, a: Operand, b: Operand) -> &mut Self {
        self.emit(Instruction::IsEqExact { fail, a, b })
    }

    pub fn is_ne_exact(&mut self, fail: u32, a: Operand, b: Operand) -> &mut Self {
        self.emit(Instruction::IsNeExact { fail, a, b })
    }

    pub fn is_integer(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsInteger { fail, src })
    }

    pub fn is_float(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsFloat { fail, src })
    }

    pub fn is_number(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsNumber { fail, src })
    }

    pub fn is_atom(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsAtom { fail, src })
    }

    pub fn is_pid(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsPid { fail, src })
    }

    pub fn is_reference(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsReference { fail, src })
    }

    pub fn is_port(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsPort { fail, src })
    }

    pub fn is_nil(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsNil { fail, src })
    }

    pub fn is_binary(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsBinary { fail, src })
    }

    pub fn is_bitstr(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsBitstr { fail, src })
    }

    pub fn is_list(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsList { fail, src })
    }

    pub fn is_nonempty_list(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsNonemptyList { fail, src })
    }

    pub fn is_tuple(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsTuple { fail, src })
    }

    pub fn is_boolean(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsBoolean { fail, src })
    }

    pub fn is_function(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsFunction { fail, src })
    }

    pub fn is_function2(&mut self, fail: u32, src: Operand, arity: Operand) -> &mut Self {
        self.emit(Instruction::IsFunction2 { fail, src, arity })
    }

    pub fn is_map(&mut self, fail: u32, src: Operand) -> &mut Self {
        self.emit(Instruction::IsMap { fail, src })
    }

    pub fn test_arity(&mut self, fail: u32, src: Operand, arity: u32) -> &mut Self {
        self.emit(Instruction::TestArity { fail, src, arity })
    }

    pub fn is_tagged_tuple(
        &mut self,
        fail: u32,
        src: Operand,
        arity: u32,
        tag: impl Into<String>,
    ) -> &mut Self {
        self.emit(Instruction::IsTaggedTuple {
            fail,
            src,
            arity,
            tag: tag.into(),
        })
    }

    // --- Control flow ---

    pub fn jump(&mut self, label: u32) -> &mut Self {
        self.emit(Instruction::Jump(label))
    }

    pub fn select_val(
        &mut self,
        src: Operand,
        fail: u32,
        pairs: Vec<(Operand, u32)>,
    ) -> &mut Self {
        self.emit(Instruction::SelectVal { src, fail, pairs })
    }

    pub fn select_tuple_arity(
        &mut self,
        src: Operand,
        fail: u32,
        pairs: Vec<(u32, u32)>,
    ) -> &mut Self {
        self.emit(Instruction::SelectTupleArity { src, fail, pairs })
    }

    // --- Tuples & Lists ---

    pub fn put_tuple2(&mut self, dst: Reg, elements: Vec<Operand>) -> &mut Self {
        self.emit(Instruction::PutTuple2 { dst, elements })
    }

    pub fn get_tuple_element(&mut self, src: Operand, index: u32, dst: Reg) -> &mut Self {
        self.emit(Instruction::GetTupleElement { src, index, dst })
    }

    pub fn put_list(&mut self, head: Operand, tail: Operand, dst: Reg) -> &mut Self {
        self.emit(Instruction::PutList { head, tail, dst })
    }

    pub fn get_list(&mut self, src: Operand, head: Reg, tail: Reg) -> &mut Self {
        self.emit(Instruction::GetList { src, head, tail })
    }

    pub fn get_hd(&mut self, src: Operand, dst: Reg) -> &mut Self {
        self.emit(Instruction::GetHd { src, dst })
    }

    pub fn get_tl(&mut self, src: Operand, dst: Reg) -> &mut Self {
        self.emit(Instruction::GetTl { src, dst })
    }

    // --- Maps ---

    pub fn put_map_assoc(
        &mut self,
        fail: u32,
        src: Operand,
        dst: Reg,
        live: u32,
        pairs: Vec<(Operand, Operand)>,
    ) -> &mut Self {
        self.emit(Instruction::PutMapAssoc {
            fail,
            src,
            dst,
            live,
            pairs,
        })
    }

    pub fn put_map_exact(
        &mut self,
        fail: u32,
        src: Operand,
        dst: Reg,
        live: u32,
        pairs: Vec<(Operand, Operand)>,
    ) -> &mut Self {
        self.emit(Instruction::PutMapExact {
            fail,
            src,
            dst,
            live,
            pairs,
        })
    }

    pub fn get_map_elements(
        &mut self,
        fail: u32,
        src: Operand,
        pairs: Vec<(Operand, Reg)>,
    ) -> &mut Self {
        self.emit(Instruction::GetMapElements { fail, src, pairs })
    }

    pub fn has_map_fields(&mut self, fail: u32, src: Operand, keys: Vec<Operand>) -> &mut Self {
        self.emit(Instruction::HasMapFields { fail, src, keys })
    }

    // --- Closures / Funs ---

    /// Emit `make_fun3`. Remember to allocate `{alloc, [{words, env.len()}, {funs, 1}]}`
    /// via `test_heap_alloc` or `allocate_heap` before calling `make_fun3` so
    /// `beam_validator` passes cleanly!
    pub fn make_fun3(&mut self, entry_label: u32, dst: Reg, env: Vec<Operand>) -> &mut Self {
        self.emit(Instruction::MakeFun3 {
            entry_label,
            dst,
            env,
        })
    }

    pub fn call_fun(&mut self, arity: u32) -> &mut Self {
        self.emit(Instruction::CallFun { arity })
    }

    pub fn call_fun2(&mut self, tag: CallFunTag, arity: u32, func: Reg) -> &mut Self {
        self.emit(Instruction::CallFun2 { tag, arity, func })
    }

    // --- Exceptions ---

    pub fn try_begin(&mut self, y_reg: u32, catch_label: u32) -> &mut Self {
        self.emit(Instruction::Try {
            y_reg,
            fail: catch_label,
        })
    }

    pub fn try_end(&mut self, y_reg: u32) -> &mut Self {
        self.emit(Instruction::TryEnd { y_reg })
    }

    pub fn try_case(&mut self, y_reg: u32) -> &mut Self {
        self.emit(Instruction::TryCase { y_reg })
    }

    pub fn try_case_end(&mut self, src: Operand) -> &mut Self {
        self.emit(Instruction::TryCaseEnd { src })
    }

    pub fn build_stacktrace(&mut self) -> &mut Self {
        self.emit(Instruction::BuildStacktrace)
    }

    pub fn raise(&mut self, stacktrace: Operand, reason: Operand) -> &mut Self {
        self.emit(Instruction::Raise { stacktrace, reason })
    }

    pub fn raw_raise(&mut self) -> &mut Self {
        self.emit(Instruction::RawRaise)
    }

    pub fn catch_begin(&mut self, y_reg: u32, catch_label: u32) -> &mut Self {
        self.emit(Instruction::Catch {
            y_reg,
            fail: catch_label,
        })
    }

    pub fn catch_end(&mut self, y_reg: u32) -> &mut Self {
        self.emit(Instruction::CatchEnd { y_reg })
    }

    pub fn badmatch(&mut self, src: Operand) -> &mut Self {
        self.emit(Instruction::Badmatch(src))
    }

    pub fn if_end(&mut self) -> &mut Self {
        self.emit(Instruction::IfEnd)
    }

    pub fn case_end(&mut self, src: Operand) -> &mut Self {
        self.emit(Instruction::CaseEnd(src))
    }

    // --- Receive ---

    pub fn loop_rec(&mut self, fail: u32, dst: Reg) -> &mut Self {
        self.emit(Instruction::LoopRec { fail, dst })
    }

    pub fn loop_rec_end(&mut self, label: u32) -> &mut Self {
        self.emit(Instruction::LoopRecEnd(label))
    }

    pub fn wait(&mut self, label: u32) -> &mut Self {
        self.emit(Instruction::Wait(label))
    }

    pub fn wait_timeout(&mut self, fail: u32, timeout: Operand) -> &mut Self {
        self.emit(Instruction::WaitTimeout { fail, timeout })
    }

    pub fn remove_message(&mut self) -> &mut Self {
        self.emit(Instruction::RemoveMessage)
    }

    pub fn timeout(&mut self) -> &mut Self {
        self.emit(Instruction::Timeout)
    }

    pub fn on_load(&mut self) -> &mut Self {
        self.emit(Instruction::OnLoad)
    }

    /// Finalize this function, commit it to the module, and return its `entry_label`.
    pub fn finish(self) -> u32 {
        let entry_label = self.entry_label;
        self.module.push_function(BuiltFunction {
            name: self.name,
            arity: self.arity,
            exported: self.exported,
            entry_label,
            instructions: self.instructions,
        });
        entry_label
    }
}
