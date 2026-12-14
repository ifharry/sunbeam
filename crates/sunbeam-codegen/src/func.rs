//! Per-function BEAM bytecode compiler, Y-register stack-frame allocator, and control-flow stack.

use std::collections::{HashMap, HashSet};

use sunbeam_beam::{
    AllocItem, BeamModuleBuilder, EtfTerm, FuncDecl, HeapNeed, Instruction, LineLocation, Mfa,
    Operand, Reg,
};
use sunbeam_ir::{
    CaptureId, FunctionKind, FuncId, IrFunction, IrModule, LocalId, SpanInfo,
};

use crate::CodegenError;
use crate::direct::{ArgumentsMode, DirectCallAnalysis, DirectFuncInfo};

/// Sentinel value patched with final `total_y_slots` once function body emission completes.
const DEALLOC_PLACEHOLDER: u32 = u32::MAX;

/// A pending abrupt jump (`break` or `continue`) crossing a `try ... finally` boundary.
#[derive(Debug, Clone)]
pub(crate) enum PendingExit {
    Break(Option<String>),
    Continue(Option<String>),
}

/// Active control-flow scope on the compiler stack (loops, switches, labeled blocks, try/finally).
#[derive(Debug, Clone)]
pub(crate) enum ControlFrame {
    /// Loop (`while`, `do-while`, `for`, `for-in`, `for-of`).
    Loop {
        label: Option<String>,
        break_label: u32,
        continue_label: u32,
        /// If this is a `for-of` / `for-await-of` loop, the Y slot holding the iterator
        /// so `sunbeam_js:iter_close/1` runs on early `break` / `return`.
        iter_y: Option<u32>,
    },
    /// `switch` statement (supports unlabeled/labeled `break`, not `continue`).
    Switch {
        label: Option<String>,
        break_label: u32,
    },
    /// Labeled non-loop statement (`label: { ... }`) — supports `break label`.
    LabeledBlock {
        label: String,
        break_label: u32,
    },
    /// Active BEAM `try` catch handler (`try { ... } catch { ... }`).
    TryCatch { y_catch: u32 },
    /// Active BEAM `try` handler guarding a `finally` block.
    TryFinally {
        y_catch: u32,
        y_mode: u32,
        y_ret: u32,
        finally_label: u32,
        /// Abrupt break/continue exits routed through this `finally` block (mode = 3 + index).
        exits: Vec<PendingExit>,
    },
}

/// Compiles a single `IrFunction` into a `BeamFuncBuilder`.
pub(crate) struct FuncCompiler<'a> {
    pub(crate) mb: &'a mut BeamModuleBuilder,
    pub(crate) module: &'a IrModule,
    pub(crate) func: &'a IrFunction,
    pub(crate) func_decls: &'a HashMap<FuncId, FuncDecl>,
    pub(crate) direct_analysis: &'a DirectCallAnalysis,
    pub(crate) direct_mode: Option<&'a DirectFuncInfo>,
    pub(crate) func_info_label: u32,

    /// Buffered body instructions (patched for `allocate` / `init_yregs` / `deallocate` on finish).
    pub(crate) body: Vec<Instruction>,

    // --- Fixed Y slot layout ---
    pub(crate) try_base: u32,
    pub(crate) max_try_depth: u32,
    pub(crate) current_try_depth: u32,
    pub(crate) y_this: u32,
    pub(crate) y_args: u32,
    pub(crate) y_env: Option<u32>,
    pub(crate) y_exports: Option<u32>,
    pub(crate) y_module: Option<u32>,
    pub(crate) y_arguments: Option<u32>,
    pub(crate) cap_base: u32,
    pub(crate) local_base: u32,

    /// Dynamic temporary Y-slot allocator (stack-like reuse to keep frames small).
    temp_base: u32,
    free_temps: Vec<u32>,
    next_temp: u32,
    max_y_slots: u32,

    /// Active nested loops, switches, labels, and try/finally handlers.
    pub(crate) control_stack: Vec<ControlFrame>,

    /// Last emitted source line (to avoid redundant `line` opcodes).
    last_line: Option<u32>,

    /// True immediately after an unconditional control transfer (`Jump`, `Return`, `throw_js`, `rethrow`)
    /// until the next `Label`. Prevents emitting unreachable instructions that confuse `beam_validator`.
    pub(crate) terminated: bool,
}

impl<'a> FuncCompiler<'a> {
    pub(crate) fn new(
        mb: &'a mut BeamModuleBuilder,
        module: &'a IrModule,
        func: &'a IrFunction,
        decl: &FuncDecl,
        func_decls: &'a HashMap<FuncId, FuncDecl>,
        direct_analysis: &'a DirectCallAnalysis,
        direct_mode: Option<&'a DirectFuncInfo>,
    ) -> Self {
        let mut next_y = 0u32;

        let (y_this, y_args, y_env) = if let Some(dinfo) = direct_mode {
            // Direct fast entry: optional y_this (x0) if `uses_this`, no y_args, optional y_env.
            let yt = if dinfo.uses_this {
                let s = next_y;
                next_y += 1;
                s
            } else {
                0
            };
            let ye = if dinfo.has_env {
                let s = next_y;
                next_y += 1;
                Some(s)
            } else {
                None
            };
            (yt, 0, ye)
        } else {
            // Standard 3-arity ABI: y(0) = This, y(1) = ArgsList
            let yt = next_y;
            next_y += 1;
            let ya = next_y;
            next_y += 1;
            (yt, ya, None)
        };

        // Unpacked captures right after prologue header slots
        let cap_base = next_y;
        next_y += func.captures.len() as u32;

        // Dedicated catch-tag Y slots for nested `try` blocks.
        // CRITICAL BEAM VM INVARIANT: BEAM scans catch tags from lowest Y index to highest,
        // so inner `try` MUST have a strictly LOWER Y index than outer `try`!
        let max_try_depth = compute_fn_max_try_depth(func);
        let try_base = next_y;
        next_y += max_try_depth;

        // Optional cached module exports/object slots for ModuleInit
        let (y_exports, y_module) = if func.kind == FunctionKind::ModuleInit {
            let e = next_y;
            next_y += 1;
            let m = next_y;
            next_y += 1;
            (Some(e), Some(m))
        } else {
            (None, None)
        };

        // Optional lazy `arguments` object slot (only allocated when `arguments` can escape;
        // pure read-only `arguments.length`/`arguments[i]` uses zero-alloc `erlang:length`/`arg_at`!).
        let args_mode = direct_analysis
            .arguments_modes
            .get(&func.id)
            .copied()
            .unwrap_or(if func.uses_arguments {
                ArgumentsMode::Lazy
            } else {
                ArgumentsMode::None
            });
        let y_arguments = if args_mode == ArgumentsMode::Lazy {
            let a = next_y;
            next_y += 1;
            Some(a)
        } else {
            None
        };

        // One Y slot per IR local variable
        let local_base = next_y;
        next_y += func.locals.len() as u32;

        let temp_base = next_y;

        Self {
            mb,
            module,
            func,
            func_decls,
            direct_analysis,
            direct_mode,
            func_info_label: decl.func_info_label,
            body: Vec::with_capacity(64),
            try_base,
            max_try_depth,
            current_try_depth: 0,
            y_this,
            y_args,
            y_env,
            y_exports,
            y_module,
            y_arguments,
            cap_base,
            local_base,
            temp_base,
            free_temps: Vec::new(),
            next_temp: temp_base,
            max_y_slots: temp_base,
            control_stack: Vec::new(),
            last_line: None,
            terminated: false,
        }
    }

    // --- Label & temp Y-slot helpers ---

    pub(crate) fn new_label(&mut self) -> u32 {
        self.mb.alloc_label()
    }

    pub(crate) fn alloc_temp(&mut self) -> u32 {
        if let Some(y) = self.free_temps.pop() {
            y
        } else {
            let y = self.next_temp;
            self.next_temp += 1;
            if self.next_temp > self.max_y_slots {
                self.max_y_slots = self.next_temp;
            }
            y
        }
    }

    pub(crate) fn free_temp(&mut self, y: u32) {
        debug_assert!(y >= self.temp_base);
        self.free_temps.push(y);
    }

    /// Allocate the catch-tag Y slot for the current `try` nesting depth.
    /// Outermost `try` gets the highest Y index in `try_base..try_base+max_try_depth`;
    /// deeper nested `try` blocks get strictly lower Y indices so BEAM always catches innermost first.
    pub(crate) fn push_try_y(&mut self) -> u32 {
        debug_assert!(self.current_try_depth < self.max_try_depth);
        let y = self.try_base + (self.max_try_depth - 1 - self.current_try_depth);
        self.current_try_depth += 1;
        y
    }

    pub(crate) fn pop_try_y(&mut self) {
        debug_assert!(self.current_try_depth > 0);
        self.current_try_depth -= 1;
    }

    pub(crate) fn local_y(&self, id: LocalId) -> Result<u32, CodegenError> {
        if (id.0 as usize) >= self.func.locals.len() {
            return Err(CodegenError::InvalidLocal(
                id.0,
                self.func.beam_name.clone(),
            ));
        }
        Ok(self.local_base + id.0)
    }

    pub(crate) fn capture_y(&self, id: CaptureId) -> Result<u32, CodegenError> {
        if (id.0 as usize) >= self.func.captures.len() {
            return Err(CodegenError::InvalidCapture(
                id.0,
                self.func.beam_name.clone(),
            ));
        }
        Ok(self.cap_base + id.0)
    }

    // --- Low-level instruction emission ---

    pub(crate) fn emit(&mut self, instr: Instruction) {
        if self.terminated {
            return;
        }
        self.body.push(instr);
    }

    pub(crate) fn emit_label(&mut self, lbl: u32) {
        self.terminated = false;
        self.body.push(Instruction::Label(lbl));
    }

    pub(crate) fn emit_jump(&mut self, lbl: u32) {
        if self.terminated {
            return;
        }
        self.body.push(Instruction::Jump(lbl));
        self.terminated = true;
    }

    pub(crate) fn emit_line(&mut self, span: SpanInfo) {
        if self.terminated || span.line == 0 {
            return;
        }
        if self.last_line != Some(span.line) {
            self.last_line = Some(span.line);
            self.body.push(Instruction::Line(Some(LineLocation {
                file: None,
                line: span.line,
            })));
        }
    }

    pub(crate) fn emit_move(&mut self, src: Operand, dst: Reg) {
        if self.terminated {
            return;
        }
        match (&src, dst) {
            (Operand::X(a), Reg::X(b)) if *a == b => return,
            (Operand::Y(a), Reg::Y(b)) if *a == b => return,
            _ => {}
        }
        self.body.push(Instruction::Move { src, dst });
    }

    pub(crate) fn emit_call_ext(&mut self, module: &str, function: &str, arity: u32) {
        if self.terminated {
            return;
        }
        self.body.push(Instruction::CallExt {
            arity,
            mfa: Mfa::new(module, function, arity),
        });
    }

    pub(crate) fn emit_test_heap(&mut self, words: u32, live: u32) {
        if self.terminated || words == 0 {
            return;
        }
        self.body.push(Instruction::TestHeap {
            heap_need: HeapNeed::Words(words),
            live,
        });
    }

    pub(crate) fn emit_test_heap_alloc(&mut self, items: Vec<AllocItem>, live: u32) {
        if self.terminated {
            return;
        }
        self.body.push(Instruction::TestHeap {
            heap_need: HeapNeed::AllocList(items),
            live,
        });
    }

    /// Emit direct `deallocate(TOTAL_Y)` + `return` (returning value already in `x0`).
    pub(crate) fn emit_raw_return(&mut self) {
        if self.terminated {
            return;
        }
        self.body.push(Instruction::Deallocate(DEALLOC_PLACEHOLDER));
        self.body.push(Instruction::Return);
        self.terminated = true;
    }

    /// Emit an Erlang list literal/constructor from values already stored in Y slots, leaving list in `x0`.
    pub(crate) fn emit_list_from_y_slots(&mut self, y_slots: &[u32]) {
        if self.terminated {
            return;
        }
        if y_slots.is_empty() {
            self.emit_move(Operand::Nil, Reg::X(0));
            return;
        }
        self.emit_test_heap((y_slots.len() as u32) * 2, 0);
        self.emit_move(Operand::Nil, Reg::X(0));
        for &y in y_slots.iter().rev() {
            self.emit(Instruction::PutList {
                head: Operand::Y(y),
                tail: Operand::X(0),
                dst: Reg::X(0),
            });
        }
    }

    /// Emit a JS `return` of the value stored in `y_val`, running all active `try_end`,
    /// `iter_close`, and `finally` blocks cleanly.
    pub(crate) fn emit_return_from_y(&mut self, y_val: u32) {
        if self.terminated {
            return;
        }
        // Snapshot frames from innermost outward until a TryFinally or top of stack.
        let mut try_catches_to_end = Vec::new();
        let mut iters_to_close = Vec::new();
        let mut hit_finally: Option<(u32, u32, u32, u32)> = None;

        for frame in self.control_stack.iter().rev() {
            match frame {
                ControlFrame::TryCatch { y_catch } => {
                    try_catches_to_end.push(*y_catch);
                }
                ControlFrame::Loop {
                    iter_y: Some(iy), ..
                } => {
                    iters_to_close.push(*iy);
                }
                ControlFrame::TryFinally {
                    y_catch,
                    y_mode,
                    y_ret,
                    finally_label,
                    ..
                } => {
                    hit_finally = Some((*y_catch, *y_mode, *y_ret, *finally_label));
                    break;
                }
                _ => {}
            }
        }

        for y_catch in try_catches_to_end {
            self.emit(Instruction::TryEnd { y_reg: y_catch });
            self.emit_move(Operand::Nil, Reg::Y(y_catch));
        }

        for iy in iters_to_close {
            self.emit_move(Operand::Y(iy), Reg::X(0));
            self.emit_call_ext("sunbeam_js", "iter_close", 1);
        }

        if let Some((y_catch, y_mode, y_ret, finally_label)) = hit_finally {
            self.emit_move(Operand::Y(y_val), Reg::Y(y_ret));
            self.emit(Instruction::TryEnd { y_reg: y_catch });
            self.emit_move(Operand::Nil, Reg::Y(y_catch));
            self.emit_move(Operand::Int(1), Reg::Y(y_mode));
            self.emit_jump(finally_label);
        } else {
            self.emit_move(Operand::Y(y_val), Reg::X(0));
            self.emit_raw_return();
        }
    }

    /// Emit `break` or `continue`, unwinding enclosing `try_end`, `iter_close`, and `finally` blocks.
    pub(crate) fn emit_break_or_continue(
        &mut self,
        is_continue: bool,
        target_label: Option<&str>,
    ) -> Result<(), CodegenError> {
        if self.terminated {
            return Ok(());
        }

        // First verify the target exists and locate its index in `control_stack`.
        let target_idx = self.find_jump_target(is_continue, target_label)?;

        // Walk from innermost frame down to `target_idx`:
        // - If we encounter a `TryFinally` BEFORE `target_idx`, route through that `finally`!
        let mut try_catches_to_end = Vec::new();
        let mut iters_to_close = Vec::new();
        let mut finally_idx: Option<usize> = None;

        for idx in (target_idx..self.control_stack.len()).rev() {
            match &self.control_stack[idx] {
                ControlFrame::TryCatch { y_catch } if idx > target_idx => {
                    try_catches_to_end.push(*y_catch);
                }
                ControlFrame::Loop {
                    iter_y: Some(iy), ..
                } => {
                    // Close iterator if we are breaking out of this loop (not continuing it!)
                    if !(is_continue && idx == target_idx) {
                        iters_to_close.push(*iy);
                    }
                }
                ControlFrame::TryFinally { .. } if idx > target_idx => {
                    finally_idx = Some(idx);
                    break;
                }
                _ => {}
            }
        }

        for y_catch in try_catches_to_end {
            self.emit(Instruction::TryEnd { y_reg: y_catch });
            self.emit_move(Operand::Nil, Reg::Y(y_catch));
        }

        for iy in iters_to_close {
            self.emit_move(Operand::Y(iy), Reg::X(0));
            self.emit_call_ext("sunbeam_js", "iter_close", 1);
        }

        if let Some(fidx) = finally_idx {
            let exit = if is_continue {
                PendingExit::Continue(target_label.map(String::from))
            } else {
                PendingExit::Break(target_label.map(String::from))
            };
            let (y_catch, y_mode, finally_label, mode_code) =
                match &mut self.control_stack[fidx] {
                    ControlFrame::TryFinally {
                        y_catch,
                        y_mode,
                        finally_label,
                        exits,
                        ..
                    } => {
                        let code = 3 + exits.len() as i64;
                        exits.push(exit);
                        (*y_catch, *y_mode, *finally_label, code)
                    }
                    _ => unreachable!(),
                };
            self.emit(Instruction::TryEnd { y_reg: y_catch });
            self.emit_move(Operand::Nil, Reg::Y(y_catch));
            self.emit_move(Operand::Int(mode_code), Reg::Y(y_mode));
            self.emit_jump(finally_label);
        } else {
            let dest_label = match &self.control_stack[target_idx] {
                ControlFrame::Loop {
                    break_label,
                    continue_label,
                    ..
                } => {
                    if is_continue {
                        *continue_label
                    } else {
                        *break_label
                    }
                }
                ControlFrame::Switch { break_label, .. }
                | ControlFrame::LabeledBlock { break_label, .. } => *break_label,
                _ => unreachable!(),
            };
            self.emit_jump(dest_label);
        }

        Ok(())
    }

    fn find_jump_target(
        &self,
        is_continue: bool,
        target_label: Option<&str>,
    ) -> Result<usize, CodegenError> {
        for (idx, frame) in self.control_stack.iter().enumerate().rev() {
            match frame {
                ControlFrame::Loop { label, .. } => {
                    if let Some(want) = target_label {
                        if label.as_deref() == Some(want) {
                            return Ok(idx);
                        }
                    } else {
                        return Ok(idx);
                    }
                }
                ControlFrame::Switch { label, .. } if !is_continue => {
                    if let Some(want) = target_label {
                        if label.as_deref() == Some(want) {
                            return Ok(idx);
                        }
                    } else {
                        return Ok(idx);
                    }
                }
                ControlFrame::LabeledBlock { label, .. } if !is_continue => {
                    if let Some(want) = target_label {
                        if label.as_str() == want {
                            return Ok(idx);
                        }
                    }
                }
                _ => {}
            }
        }
        if is_continue {
            Err(CodegenError::InvalidContinue(target_label.map(String::from)))
        } else {
            Err(CodegenError::InvalidBreak(target_label.map(String::from)))
        }
    }

    /// Emit function prologue (initialization of exports/module/arguments/locals/params),
    /// body statements, and implicit trailing `return undefined`.
    pub(crate) fn compile_body(&mut self) -> Result<(), CodegenError> {
        let mod_atom = self.module.module_atom.clone();

        // 1. Initialize module exports & module object if ModuleInit
        if let (Some(ye), Some(ym)) = (self.y_exports, self.y_module) {
            self.emit_move(Operand::atom(mod_atom.clone()), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "module_exports", 1);
            self.emit_move(Operand::X(0), Reg::Y(ye));

            self.emit_move(Operand::atom(mod_atom), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "module_object", 1);
            self.emit_move(Operand::X(0), Reg::Y(ym));
        }

        // 2. Initialize lazy `arguments` slot to `undefined` (materialized on first escaping access!)
        if let Some(ya) = self.y_arguments {
            self.emit_move(Operand::atom("undefined"), Reg::Y(ya));
        }

        // 3. Initialize all non-parameter locals:
        //    - non-cell locals -> `undefined`
        //    - cell locals -> `sunbeam_rt:cell_new(undefined)` (deferred past leading guard
        //      statements like `if (!keys || keys.length === 0) return done();` whenever none of
        //      those leading statements reference or capture any non-parameter cell local!).
        let param_locals: HashSet<LocalId> = self.func.params.iter().map(|p| p.local).collect();
        let non_param_cells: Vec<(LocalId, u32)> = self
            .func
            .locals
            .iter()
            .filter(|l| l.is_cell && !param_locals.contains(&l.id))
            .map(|l| (l.id, self.local_base + l.id.0))
            .collect();
        let non_param_cell_set: HashSet<LocalId> =
            non_param_cells.iter().map(|(id, _)| *id).collect();
        let defer_cell_idx = if non_param_cell_set.is_empty()
            || self.func.params.iter().any(|p| {
                p.default
                    .as_ref()
                    .is_some_and(|e| expr_mentions_any_local(e, &non_param_cell_set))
            }) {
            0
        } else {
            self.func
                .body
                .iter()
                .take_while(|stmt| !stmt_mentions_any_local(stmt, &non_param_cell_set))
                .count()
        };

        for local in &self.func.locals {
            let y = self.local_base + local.id.0;
            if param_locals.contains(&local.id) {
                continue;
            }
            if local.is_cell && defer_cell_idx == 0 {
                self.emit_move(Operand::atom("undefined"), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cell_new", 1);
                self.emit_move(Operand::X(0), Reg::Y(y));
            } else {
                self.emit_move(Operand::atom("undefined"), Reg::Y(y));
            }
        }

        // 4. Bind formal parameters:
        //    - In direct fast-entry mode, incoming x(0..N) are ALREADY moved directly into
        //      `Y(local_y(param.local))` in `finish()` prologue! Only apply default/cell_new if needed.
        //    - In standard 3-arity mode, unpack from `ArgsList` (`y_args`) inline via BEAM
        //      `is_nonempty_list` + `get_list` (zero `sunbeam_rt:arg_at/2` external calls!).
        if self.direct_mode.is_some() {
            for param in &self.func.params {
                if param.default.is_none() && !param.is_cell {
                    continue;
                }
                let y_slot = self.local_y(param.local)?;
                if let Some(default_expr) = &param.default {
                    let skip_lbl = self.new_label();
                    self.emit(Instruction::IsEqExact {
                        fail: skip_lbl,
                        a: Operand::Y(y_slot),
                        b: Operand::atom("undefined"),
                    });
                    self.emit_expr(default_expr)?;
                    self.emit_move(Operand::X(0), Reg::Y(y_slot));
                    self.emit_label(skip_lbl);
                }
                if param.is_cell {
                    self.emit_move(Operand::Y(y_slot), Reg::X(0));
                    self.emit_call_ext("sunbeam_rt", "cell_new", 1);
                    self.emit_move(Operand::X(0), Reg::Y(y_slot));
                }
            }
        } else {
        let all_simple_params = !self.func.params.is_empty()
            && self
                .func
                .params
                .iter()
                .all(|p| !p.is_rest && !p.is_cell && p.default.is_none());

        if all_simple_params {
            self.emit_move(Operand::Y(self.y_args), Reg::X(1));
            let last_idx = self.func.params.len() - 1;
            for (idx, param) in self.func.params.iter().enumerate() {
                let y_slot = self.local_y(param.local)?;
                let empty_lbl = self.new_label();
                let next_lbl = self.new_label();

                self.emit(Instruction::IsNonemptyList {
                    fail: empty_lbl,
                    src: Operand::X(1),
                });
                self.emit(Instruction::GetList {
                    src: Operand::X(1),
                    head: Reg::Y(y_slot),
                    tail: Reg::X(1),
                });
                self.emit_jump(next_lbl);

                self.emit_label(empty_lbl);
                self.emit_move(Operand::atom("undefined"), Reg::Y(y_slot));
                if idx < last_idx {
                    self.emit_move(Operand::Nil, Reg::X(1));
                }
                self.emit_label(next_lbl);
            }
        } else if !self.func.params.is_empty() {
            let y_tail = self.alloc_temp();
            self.emit_move(Operand::Y(self.y_args), Reg::Y(y_tail));
            let last_idx = self.func.params.len() - 1;

            for (idx, param) in self.func.params.iter().enumerate() {
                let y_slot = self.local_y(param.local)?;

                if param.is_rest {
                    self.emit_move(Operand::Y(self.y_args), Reg::X(0));
                    self.emit_move(Operand::Int(idx as i64), Reg::X(1));
                    self.emit_call_ext("sunbeam_rt", "rest_args", 2);
                } else {
                    let empty_lbl = self.new_label();
                    let have_lbl = self.new_label();

                    self.emit_move(Operand::Y(y_tail), Reg::X(1));
                    self.emit(Instruction::IsNonemptyList {
                        fail: empty_lbl,
                        src: Operand::X(1),
                    });
                    if idx < last_idx {
                        self.emit(Instruction::GetList {
                            src: Operand::X(1),
                            head: Reg::X(0),
                            tail: Reg::Y(y_tail),
                        });
                    } else {
                        self.emit(Instruction::GetList {
                            src: Operand::X(1),
                            head: Reg::X(0),
                            tail: Reg::X(1),
                        });
                    }
                    self.emit_jump(have_lbl);

                    self.emit_label(empty_lbl);
                    self.emit_move(Operand::atom("undefined"), Reg::X(0));
                    if idx < last_idx {
                        self.emit_move(Operand::Nil, Reg::Y(y_tail));
                    }
                    self.emit_label(have_lbl);
                }

                if let Some(default_expr) = &param.default {
                    let y_tmp = self.alloc_temp();
                    self.emit_move(Operand::X(0), Reg::Y(y_tmp));
                    let skip_lbl = self.new_label();
                    self.emit(Instruction::IsEqExact {
                        fail: skip_lbl,
                        a: Operand::Y(y_tmp),
                        b: Operand::atom("undefined"),
                    });
                    self.emit_expr(default_expr)?;
                    self.emit_move(Operand::X(0), Reg::Y(y_tmp));
                    self.emit_label(skip_lbl);
                    self.emit_move(Operand::Y(y_tmp), Reg::X(0));
                    self.free_temp(y_tmp);
                }

                if param.is_cell {
                    self.emit_call_ext("sunbeam_rt", "cell_new", 1);
                }
                self.emit_move(Operand::X(0), Reg::Y(y_slot));
            }
            self.free_temp(y_tail);
        }
        }

        // 5. Compile function body statements (allocating deferred non-param cells right
        //    after any leading cell-free early-return guard statements!).
        if defer_cell_idx > 0 {
            self.emit_stmts(&self.func.body[..defer_cell_idx])?;
            if !self.terminated {
                for &(_lid, y) in &non_param_cells {
                    self.emit_move(Operand::atom("undefined"), Reg::X(0));
                    self.emit_call_ext("sunbeam_rt", "cell_new", 1);
                    self.emit_move(Operand::X(0), Reg::Y(y));
                }
            }
            self.emit_stmts(&self.func.body[defer_cell_idx..])?;
        } else {
            self.emit_stmts(&self.func.body)?;
        }

        // 6. Implicit trailing `return undefined` if control can fall off the end
        if !self.terminated {
            self.emit_move(Operand::atom("undefined"), Reg::X(0));
            self.emit_raw_return();
        }

        Ok(())
    }

    /// Emit final patched function (prologue + body) into `BeamModuleBuilder`.
    pub(crate) fn finish(self, decl: &FuncDecl) {
        let total_y = self.max_y_slots;
        let use_spill = total_y > crate::y_spill::MAX_DIRECT_Y;
        let real_y = if use_spill { crate::y_spill::REAL_FRAME_Y } else { total_y };
        let num_caps = self.func.captures.len() as u32;
        let cap_base = self.cap_base;
        let y_this = self.y_this;
        let y_args = self.y_args;
        let func_info_label = self.func_info_label;
        let line = self.func.span.line;

        let mut fb = if line > 0 {
            self.mb.define_function_at_line(decl, line)
        } else {
            self.mb.define_function(decl)
        };

        if let Some(dinfo) = self.direct_mode {
            let arg_offset = u32::from(dinfo.uses_this);
            let env_x = arg_offset + dinfo.num_params as u32;
            // Guard EnvTuple arity BEFORE `allocate` for strict OTP 29 `beam_validator`.
            if dinfo.has_env {
                fb.is_tuple(func_info_label, Operand::X(env_x));
                fb.test_arity(func_info_label, Operand::X(env_x), num_caps);
            }

            fb.allocate(real_y, dinfo.direct_arity);

            let mut initialized_ys: HashSet<u32> = HashSet::new();
            let mut spilled_init_params: Vec<(u32, u32)> = Vec::new();
            let mut spilled_init_caps: Vec<(u32, u32)> = Vec::new();
            if dinfo.uses_this {
                fb.move_op(Operand::X(0), Reg::Y(y_this));
                initialized_ys.insert(y_this);
            }
            if dinfo.has_env {
                if let Some(ye) = self.y_env {
                    fb.move_op(Operand::X(env_x), Reg::Y(ye));
                    initialized_ys.insert(ye);
                }
                for i in 0..num_caps {
                    let y = cap_base + i;
                    if use_spill && y >= crate::y_spill::MAX_DIRECT_Y {
                        spilled_init_caps.push((i, y));
                    } else {
                        fb.get_tuple_element(Operand::X(env_x), i, Reg::Y(y));
                        initialized_ys.insert(y);
                    }
                }
            }
            for (idx, param) in self.func.params.iter().enumerate() {
                let y = self.local_base + param.local.0;
                if use_spill && y >= crate::y_spill::MAX_DIRECT_Y {
                    spilled_init_params.push((arg_offset + idx as u32, y));
                } else {
                    fb.move_op(Operand::X(arg_offset + idx as u32), Reg::Y(y));
                    initialized_ys.insert(y);
                }
            }

            let uninit: Vec<u32> = (0..real_y)
                .filter(|y| !initialized_ys.contains(y))
                .collect();
            if !uninit.is_empty() {
                fb.init_yregs(&uninit);
            }

            if use_spill {
                // Save env_x if needed before spill_new
                let saved_env_y = crate::y_spill::Y_SPILL_TAB + 1;
                if !spilled_init_caps.is_empty() {
                    fb.move_op(Operand::X(env_x), Reg::Y(saved_env_y));
                }
                // Save spilled param X regs into temporary save slots
                for (si, &(xr, _)) in spilled_init_params.iter().enumerate() {
                    fb.move_op(Operand::X(xr), Reg::Y(crate::y_spill::Y_SPILL_TAB + 2 + si as u32));
                }
                fb.call_ext("sunbeam_rt", "spill_new", 0);
                fb.move_op(Operand::X(0), Reg::Y(crate::y_spill::Y_SPILL_TAB));
                for (ci, y) in spilled_init_caps {
                    fb.get_tuple_element(Operand::Y(saved_env_y), ci, Reg::X(2));
                    fb.move_op(Operand::Y(crate::y_spill::Y_SPILL_TAB), Reg::X(0));
                    fb.move_op(Operand::Int(y as i64), Reg::X(1));
                    fb.call_ext("sunbeam_rt", "spill_put", 3);
                }
                for (si, &(_, y)) in spilled_init_params.iter().enumerate() {
                    fb.move_op(Operand::Y(crate::y_spill::Y_SPILL_TAB + 2 + si as u32), Reg::X(2));
                    fb.move_op(Operand::Y(crate::y_spill::Y_SPILL_TAB), Reg::X(0));
                    fb.move_op(Operand::Int(y as i64), Reg::X(1));
                    fb.call_ext("sunbeam_rt", "spill_put", 3);
                }
            }
        } else {
            // Guard EnvTuple arity BEFORE `allocate` so failure cleanly jumps to `func_info_label`
            // with no allocated stack frame (strict OTP 29 `beam_validator` requirement!).
            if num_caps > 0 {
                fb.is_tuple(func_info_label, Operand::X(2));
                fb.test_arity(func_info_label, Operand::X(2), num_caps);
            }

            // Allocate stack frame preserving all 3 incoming registers (x0=This, x1=Args, x2=Env)
            fb.allocate(real_y, 3);
            fb.move_op(Operand::X(0), Reg::Y(y_this));
            fb.move_op(Operand::X(1), Reg::Y(y_args));

            // Unpack all captures from x2 into dedicated Y slots
            let mut spilled_init_caps: Vec<(u32, u32)> = Vec::new();
            for i in 0..num_caps {
                let y = cap_base + i;
                if use_spill && y >= crate::y_spill::MAX_DIRECT_Y {
                    spilled_init_caps.push((i, y));
                } else {
                    fb.get_tuple_element(Operand::X(2), i, Reg::Y(y));
                }
            }

            // Initialize all remaining Y slots (after y_this, y_args, captures) to `nil`
            // so every Y register is initialized on every path for `beam_validator`.
            let first_uninit = (cap_base + num_caps).min(crate::y_spill::MAX_DIRECT_Y);
            if first_uninit < real_y {
                let yregs: Vec<u32> = (first_uninit..real_y).collect();
                fb.init_yregs(&yregs);
            }

            if use_spill {
                let saved_env_y = crate::y_spill::Y_SPILL_TAB + 1;
                if !spilled_init_caps.is_empty() {
                    fb.move_op(Operand::X(2), Reg::Y(saved_env_y));
                }
                fb.call_ext("sunbeam_rt", "spill_new", 0);
                fb.move_op(Operand::X(0), Reg::Y(crate::y_spill::Y_SPILL_TAB));
                for (ci, y) in spilled_init_caps {
                    fb.get_tuple_element(Operand::Y(saved_env_y), ci, Reg::X(2));
                    fb.move_op(Operand::Y(crate::y_spill::Y_SPILL_TAB), Reg::X(0));
                    fb.move_op(Operand::Int(y as i64), Reg::X(1));
                    fb.call_ext("sunbeam_rt", "spill_put", 3);
                }
            }
        }

        // Emit body instructions, patching placeholder deallocate sizes (and spilling Y >= 850 if needed)
        let final_body = if use_spill {
            crate::y_spill::rewrite_body_with_spills(self.body, DEALLOC_PLACEHOLDER)
        } else {
            self.body
        };

        for instr in final_body {
            match instr {
                Instruction::Deallocate(DEALLOC_PLACEHOLDER) => {
                    fb.deallocate(real_y);
                }
                other => {
                    fb.emit(other);
                }
            }
        }

        fb.finish();
    }
}

/// Top-level helper to compile one `IrFunction` into `BeamModuleBuilder`.
pub(crate) fn compile_ir_function(
    mb: &mut BeamModuleBuilder,
    module: &IrModule,
    func: &IrFunction,
    decl: &FuncDecl,
    func_decls: &HashMap<FuncId, FuncDecl>,
    direct_analysis: &DirectCallAnalysis,
    direct_mode: Option<&DirectFuncInfo>,
) -> Result<(), CodegenError> {
    let mut fc = FuncCompiler::new(
        mb,
        module,
        func,
        decl,
        func_decls,
        direct_analysis,
        direct_mode,
    );
    fc.compile_body()?;
    fc.finish(decl);
    Ok(())
}

/// Helper for encoding compile-time Erlang `EtfTerm` for JS `Float` (including NaN/Inf/-Inf).
pub(crate) fn js_float_operand(f: f64) -> Operand {
    if f.is_nan() {
        Operand::Literal(EtfTerm::Tuple(vec![
            EtfTerm::Atom("ts_num".into()),
            EtfTerm::Atom("nan".into()),
        ]))
    } else if f.is_infinite() {
        let tag = if f.is_sign_positive() {
            "inf"
        } else {
            "neg_inf"
        };
        Operand::Literal(EtfTerm::Tuple(vec![
            EtfTerm::Atom("ts_num".into()),
            EtfTerm::Atom(tag.into()),
        ]))
    } else {
        Operand::Float(f)
    }
}

/// Compute the maximum number of simultaneously active BEAM `try` catch tags in `func`.
fn compute_fn_max_try_depth(func: &IrFunction) -> u32 {
    let mut max_d = stmts_max_try_depth(&func.body);
    for p in &func.params {
        if let Some(def) = &p.default {
            max_d = max_d.max(expr_max_try_depth(def));
        }
    }
    max_d
}

fn stmts_max_try_depth(stmts: &[sunbeam_ir::IrStmt]) -> u32 {
    stmts.iter().map(stmt_max_try_depth).max().unwrap_or(0)
}

fn stmt_max_try_depth(stmt: &sunbeam_ir::IrStmt) -> u32 {
    use sunbeam_ir::IrStmtKind;
    match &stmt.kind {
        IrStmtKind::Empty | IrStmtKind::Debugger | IrStmtKind::Break(_) | IrStmtKind::Continue(_) => 0,
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => expr_max_try_depth(e),
        IrStmtKind::ExportAll { .. } => 0,
        IrStmtKind::Return(opt) | IrStmtKind::VarDecl { init: opt, .. } => {
            opt.as_ref().map_or(0, expr_max_try_depth)
        }
        IrStmtKind::Block(stmts) => stmts_max_try_depth(stmts),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => expr_max_try_depth(cond)
            .max(stmts_max_try_depth(then_branch))
            .max(stmts_max_try_depth(else_branch)),
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            expr_max_try_depth(cond).max(stmts_max_try_depth(body))
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => stmts_max_try_depth(init)
            .max(cond.as_ref().map_or(0, expr_max_try_depth))
            .max(update.as_ref().map_or(0, expr_max_try_depth))
            .max(stmts_max_try_depth(body)),
        IrStmtKind::ForIn { object, body, .. } => {
            expr_max_try_depth(object).max(stmts_max_try_depth(body))
        }
        IrStmtKind::ForOf { iterable, body, .. } => {
            expr_max_try_depth(iterable).max(stmts_max_try_depth(body))
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            let mut m = expr_max_try_depth(discriminant);
            for c in cases {
                if let Some(t) = &c.test {
                    m = m.max(expr_max_try_depth(t));
                }
                m = m.max(stmts_max_try_depth(&c.consequent));
            }
            m
        }
        IrStmtKind::Labeled { body, .. } => stmt_max_try_depth(body),
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            let body_d = stmts_max_try_depth(body);
            let catch_d = catch.as_ref().map_or(0, |c| stmts_max_try_depth(&c.body));
            let fin_d = finally.as_deref().map_or(0, stmts_max_try_depth);
            match (catch.is_some(), finally.is_some()) {
                (false, false) => body_d,
                (true, false) => (1 + body_d).max(catch_d),
                (false, true) => (1 + body_d).max(fin_d),
                (true, true) => (2 + body_d).max(1 + catch_d).max(fin_d),
            }
        }
    }
}

fn expr_max_try_depth(expr: &sunbeam_ir::IrExpr) -> u32 {
    use sunbeam_ir::{IrArrayElem, IrCallArg, IrExprKind, IrObjProp, IrOptionalOp};
    match &expr.kind {
        IrExprKind::BlockExpr { stmts, result } => {
            stmts_max_try_depth(stmts).max(expr_max_try_depth(result))
        }
        IrExprKind::DynamicImport(e)
        | IrExprKind::Require(e)
        | IrExprKind::RequireResolve(e)
        | IrExprKind::Unary { operand: e, .. }
        | IrExprKind::Await(e)
        | IrExprKind::ArrayRest { iterable: e, .. }
        | IrExprKind::PrivateMember { object: e, .. } => expr_max_try_depth(e),
        IrExprKind::Yield { value, .. } => value.as_ref().map_or(0, |e| expr_max_try_depth(e)),
        IrExprKind::Member { object, property }
        | IrExprKind::Delete { object, property }
        | IrExprKind::InitPrivate {
            object,
            value: property,
            ..
        }
        | IrExprKind::SuperMember {
            super_class: object,
            property,
        }
        | IrExprKind::Binary {
            left: object,
            right: property,
            ..
        }
        | IrExprKind::Logical {
            left: object,
            right: property,
            ..
        } => expr_max_try_depth(object).max(expr_max_try_depth(property)),
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => expr_max_try_depth(cond)
            .max(expr_max_try_depth(consequent))
            .max(expr_max_try_depth(alternate)),
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            target_max_try_depth(target).max(expr_max_try_depth(value))
        }
        IrExprKind::Update { target, .. } => target_max_try_depth(target),
        IrExprKind::Sequence(es) => es.iter().map(expr_max_try_depth).max().unwrap_or(0),
        IrExprKind::Array(elems) => elems
            .iter()
            .map(|el| match el {
                IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => expr_max_try_depth(e),
                IrArrayElem::Hole => 0,
            })
            .max()
            .unwrap_or(0),
        IrExprKind::Object(props) => props
            .iter()
            .map(|p| match p {
                IrObjProp::KeyValue { key, value } => {
                    expr_max_try_depth(key).max(expr_max_try_depth(value))
                }
                IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                    expr_max_try_depth(key).max(expr_max_try_depth(func))
                }
                IrObjProp::Spread(e) => expr_max_try_depth(e),
            })
            .max()
            .unwrap_or(0),
        IrExprKind::TemplateLiteral { exprs, .. } => {
            exprs.iter().map(expr_max_try_depth).max().unwrap_or(0)
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => expr_max_try_depth(tag)
            .max(this_expr.as_deref().map_or(0, expr_max_try_depth))
            .max(exprs.iter().map(expr_max_try_depth).max().unwrap_or(0)),
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            let mut m = expr_max_try_depth(callee);
            for a in args {
                let e = match a {
                    IrCallArg::Expr(e) | IrCallArg::Spread(e) => e,
                };
                m = m.max(expr_max_try_depth(e));
            }
            m
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        }
        | IrExprKind::SuperMethodCall {
            super_class: object,
            property,
            args,
        } => {
            let mut m = expr_max_try_depth(object).max(expr_max_try_depth(property));
            for a in args {
                let e = match a {
                    IrCallArg::Expr(e) | IrCallArg::Spread(e) => e,
                };
                m = m.max(expr_max_try_depth(e));
            }
            m
        }
        IrExprKind::SuperCall { super_class, args } => {
            let mut m = expr_max_try_depth(super_class);
            for a in args {
                let e = match a {
                    IrCallArg::Expr(e) | IrCallArg::Spread(e) => e,
                };
                m = m.max(expr_max_try_depth(e));
            }
            m
        }
        IrExprKind::OptionalChain { base, chain } => {
            let mut m = expr_max_try_depth(base);
            for op in chain {
                match op {
                    IrOptionalOp::Member { property, .. } => {
                        m = m.max(expr_max_try_depth(property));
                    }
                    IrOptionalOp::Call { args, .. } => {
                        for a in args {
                            let e = match a {
                                IrCallArg::Expr(e) | IrCallArg::Spread(e) => e,
                            };
                            m = m.max(expr_max_try_depth(e));
                        }
                    }
                }
            }
            m
        }
        IrExprKind::Class {
            super_class,
            members,
            ..
        } => {
            let mut m = super_class.as_deref().map_or(0, expr_max_try_depth);
            for mem in members {
                m = m
                    .max(expr_max_try_depth(&mem.key))
                    .max(expr_max_try_depth(&mem.func));
            }
            m
        }
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => expr_max_try_depth(source).max(
            excluded_keys
                .iter()
                .map(expr_max_try_depth)
                .max()
                .unwrap_or(0),
        ),
        _ => 0,
    }
}

fn target_max_try_depth(target: &sunbeam_ir::IrAssignTarget) -> u32 {
    use sunbeam_ir::IrAssignTarget;
    match target {
        IrAssignTarget::Member { object, property }
        | IrAssignTarget::SuperMember {
            super_class: object,
            property,
        } => expr_max_try_depth(object).max(expr_max_try_depth(property)),
        IrAssignTarget::PrivateMember { object, .. } => expr_max_try_depth(object),
        _ => 0,
    }
}

fn stmts_mention_any_local(stmts: &[sunbeam_ir::IrStmt], set: &HashSet<LocalId>) -> bool {
    stmts.iter().any(|s| stmt_mentions_any_local(s, set))
}

fn stmt_mentions_any_local(stmt: &sunbeam_ir::IrStmt, set: &HashSet<LocalId>) -> bool {
    use sunbeam_ir::IrStmtKind;
    match &stmt.kind {
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => false,
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => expr_mentions_any_local(e, set),
        IrStmtKind::Return(opt) => opt.as_ref().is_some_and(|e| expr_mentions_any_local(e, set)),
        IrStmtKind::VarDecl { local, init, .. } => {
            set.contains(local) || init.as_ref().is_some_and(|e| expr_mentions_any_local(e, set))
        }
        IrStmtKind::Block(s) => stmts_mention_any_local(s, set),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            expr_mentions_any_local(cond, set)
                || stmts_mention_any_local(then_branch, set)
                || stmts_mention_any_local(else_branch, set)
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            expr_mentions_any_local(cond, set) || stmts_mention_any_local(body, set)
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            stmts_mention_any_local(init, set)
                || cond.as_ref().is_some_and(|e| expr_mentions_any_local(e, set))
                || update
                    .as_ref()
                    .is_some_and(|e| expr_mentions_any_local(e, set))
                || stmts_mention_any_local(body, set)
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            target_mentions_any_local(target, set)
                || expr_mentions_any_local(object, set)
                || stmts_mention_any_local(body, set)
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            target_mentions_any_local(target, set)
                || expr_mentions_any_local(iterable, set)
                || stmts_mention_any_local(body, set)
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            expr_mentions_any_local(discriminant, set)
                || cases.iter().any(|c| {
                    c.test
                        .as_ref()
                        .is_some_and(|t| expr_mentions_any_local(t, set))
                        || stmts_mention_any_local(&c.consequent, set)
                })
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            stmts_mention_any_local(body, set)
                || catch.as_ref().is_some_and(|c| {
                    c.binding.is_some_and(|p| set.contains(&p))
                        || stmts_mention_any_local(&c.body, set)
                })
                || finally
                    .as_ref()
                    .is_some_and(|f| stmts_mention_any_local(f, set))
        }
        IrStmtKind::Labeled { body, .. } => stmt_mentions_any_local(body, set),
    }
}

fn target_mentions_any_local(target: &sunbeam_ir::IrAssignTarget, set: &HashSet<LocalId>) -> bool {
    use sunbeam_ir::IrAssignTarget;
    match target {
        IrAssignTarget::Local(l) | IrAssignTarget::CellLocal(l) => set.contains(l),
        IrAssignTarget::Member { object, property } => {
            expr_mentions_any_local(object, set) || expr_mentions_any_local(property, set)
        }
        IrAssignTarget::PrivateMember { object, .. } => expr_mentions_any_local(object, set),
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => expr_mentions_any_local(super_class, set) || expr_mentions_any_local(property, set),
        _ => false,
    }
}

fn expr_mentions_any_local(expr: &sunbeam_ir::IrExpr, set: &HashSet<LocalId>) -> bool {
    use sunbeam_ir::{CaptureSource, IrArrayElem, IrCallArg, IrExprKind, IrObjProp, IrOptionalOp};
    match &expr.kind {
        IrExprKind::Local(l) | IrExprKind::CellLocal(l) => set.contains(l),
        IrExprKind::MakeClosure { captures, .. } => captures
            .iter()
            .any(|c| matches!(c, CaptureSource::ParentLocal(l) if set.contains(l))),
        IrExprKind::Class {
            super_class,
            ctor_captures,
            members,
            static_init_captures,
            ..
        } => {
            ctor_captures
                .iter()
                .any(|c| matches!(c, CaptureSource::ParentLocal(l) if set.contains(l)))
                || static_init_captures
                    .iter()
                    .any(|c| matches!(c, CaptureSource::ParentLocal(l) if set.contains(l)))
                || super_class
                    .as_deref()
                    .is_some_and(|sc| expr_mentions_any_local(sc, set))
                || members.iter().any(|m| {
                    expr_mentions_any_local(&m.key, set) || expr_mentions_any_local(&m.func, set)
                })
        }
        IrExprKind::Array(elems) => elems.iter().any(|el| match el {
            IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => expr_mentions_any_local(e, set),
            IrArrayElem::Hole => false,
        }),
        IrExprKind::Object(props) => props.iter().any(|p| match p {
            IrObjProp::KeyValue { key, value } => {
                expr_mentions_any_local(key, set) || expr_mentions_any_local(value, set)
            }
            IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                expr_mentions_any_local(key, set) || expr_mentions_any_local(func, set)
            }
            IrObjProp::Spread(e) => expr_mentions_any_local(e, set),
        }),
        IrExprKind::TemplateLiteral { exprs, .. } => {
            exprs.iter().any(|e| expr_mentions_any_local(e, set))
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            expr_mentions_any_local(tag, set)
                || this_expr
                    .as_deref()
                    .is_some_and(|t| expr_mentions_any_local(t, set))
                || exprs.iter().any(|e| expr_mentions_any_local(e, set))
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => {
            expr_mentions_any_local(object, set) || expr_mentions_any_local(property, set)
        }
        IrExprKind::PrivateMember { object, .. } => expr_mentions_any_local(object, set),
        IrExprKind::InitPrivate { object, value, .. } => {
            expr_mentions_any_local(object, set) || expr_mentions_any_local(value, set)
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => expr_mentions_any_local(super_class, set) || expr_mentions_any_local(property, set),
        IrExprKind::SuperCall { super_class, args } => {
            expr_mentions_any_local(super_class, set)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_mentions_any_local(e, set)
                })
        }
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => {
            expr_mentions_any_local(super_class, set)
                || expr_mentions_any_local(property, set)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_mentions_any_local(e, set)
                })
        }
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            expr_mentions_any_local(callee, set)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_mentions_any_local(e, set)
                })
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            expr_mentions_any_local(object, set)
                || expr_mentions_any_local(property, set)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_mentions_any_local(e, set)
                })
        }
        IrExprKind::OptionalChain { base, chain } => {
            expr_mentions_any_local(base, set)
                || chain.iter().any(|step| match step {
                    IrOptionalOp::Member { property, .. } => expr_mentions_any_local(property, set),
                    IrOptionalOp::Call { args, .. } => args.iter().any(|a| {
                        let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                        expr_mentions_any_local(e, set)
                    }),
                })
        }
        IrExprKind::Unary { operand, .. }
        | IrExprKind::Await(operand)
        | IrExprKind::DynamicImport(operand)
        | IrExprKind::Require(operand)
        | IrExprKind::RequireResolve(operand)
        | IrExprKind::ArrayRest {
            iterable: operand, ..
        } => expr_mentions_any_local(operand, set),
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            expr_mentions_any_local(left, set) || expr_mentions_any_local(right, set)
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            expr_mentions_any_local(cond, set)
                || expr_mentions_any_local(consequent, set)
                || expr_mentions_any_local(alternate, set)
        }
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            target_mentions_any_local(target, set) || expr_mentions_any_local(value, set)
        }
        IrExprKind::Update { target, .. } => target_mentions_any_local(target, set),
        IrExprKind::Sequence(exprs) => exprs.iter().any(|e| expr_mentions_any_local(e, set)),
        IrExprKind::Yield { value, .. } => value
            .as_deref()
            .is_some_and(|e| expr_mentions_any_local(e, set)),
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            expr_mentions_any_local(source, set)
                || excluded_keys
                    .iter()
                    .any(|k| expr_mentions_any_local(k, set))
        }
        IrExprKind::BlockExpr { stmts, result } => {
            stmts_mention_any_local(stmts, set) || expr_mentions_any_local(result, set)
        }
        _ => false,
    }
}
