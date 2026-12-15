//! Statement and structured control-flow lowering (`IrStmt` -> BEAM bytecode).

use sunbeam_beam::{Instruction, Operand, Reg};
use sunbeam_ir::{FunctionKind, IrCatchClause, IrExpr, IrExprKind, IrStmt, IrStmtKind, IrSwitchCase};

use crate::CodegenError;
use crate::func::{ControlFrame, FuncCompiler, PendingExit};

impl<'a> FuncCompiler<'a> {
    pub(crate) fn emit_stmts(&mut self, stmts: &[IrStmt]) -> Result<(), CodegenError> {
        for stmt in stmts {
            if self.terminated {
                break;
            }
            self.emit_stmt(stmt)?;
        }
        Ok(())
    }

    pub(crate) fn emit_stmt(&mut self, stmt: &IrStmt) -> Result<(), CodegenError> {
        if self.terminated {
            return Ok(());
        }
        self.emit_line(stmt.span);
        self.emit_stmt_kind(&stmt.kind, None)
    }

    fn emit_stmt_kind(
        &mut self,
        kind: &IrStmtKind,
        outer_label: Option<&str>,
    ) -> Result<(), CodegenError> {
        match kind {
            IrStmtKind::Empty | IrStmtKind::Debugger => Ok(()),

            IrStmtKind::Expr(expr) => {
                self.emit_expr(expr)?;
                Ok(())
            }

            IrStmtKind::Block(stmts) => self.emit_stmts(stmts),

            IrStmtKind::VarDecl {
                local,
                init,
                is_cell,
            } => {
                let y_slot = self.local_y(*local)?;
                if let Some(init_expr) = init {
                    self.emit_expr(init_expr)?;
                } else {
                    self.emit_move(Operand::atom("undefined"), Reg::X(0));
                }
                if *is_cell {
                    self.emit_call_ext("sunbeam_rt", "cell_new", 1);
                }
                self.emit_move(Operand::X(0), Reg::Y(y_slot));
                Ok(())
            }

            IrStmtKind::Return(opt_expr) => {
                let y_val = self.alloc_temp();
                if let Some(expr) = opt_expr {
                    let tail_async_ok = self.func.kind == FunctionKind::Async
                        && !self.control_stack.iter().any(|f| {
                            matches!(
                                f,
                                ControlFrame::TryCatch { .. }
                                    | ControlFrame::TryFinally { .. }
                                    | ControlFrame::Loop { iter_y: Some(_), .. }
                            )
                        });
                    match (&expr.kind, tail_async_ok) {
                        (IrExprKind::Call { callee, args }, true) => {
                            self.emit_call_expr_with_prefix(callee, args, "call_tail_async")?;
                        }
                        (
                            IrExprKind::MethodCall {
                                object,
                                property,
                                args,
                            },
                            true,
                        ) => {
                            self.emit_method_call_expr_with_prefix(
                                object,
                                property,
                                args,
                                "call_method_tail_async",
                            )?;
                        }
                        _ => {
                            self.emit_expr(expr)?;
                        }
                    }
                    self.emit_move(Operand::X(0), Reg::Y(y_val));
                } else {
                    self.emit_move(Operand::atom("undefined"), Reg::Y(y_val));
                }
                self.emit_return_from_y(y_val);
                self.free_temp(y_val);
                Ok(())
            }

            IrStmtKind::Throw(expr) => {
                self.emit_expr(expr)?;
                self.emit_call_ext("sunbeam_rt", "throw_js", 1);
                Ok(())
            }

            IrStmtKind::If {
                cond,
                then_branch,
                else_branch,
            } => {
                let else_lbl = self.new_label();
                let end_lbl = self.new_label();

                self.emit_branch_if_falsy(cond, else_lbl)?;

                self.emit_stmts(then_branch)?;
                if !self.terminated {
                    self.emit_jump(end_lbl);
                }

                self.emit_label(else_lbl);
                self.emit_stmts(else_branch)?;
                if !self.terminated {
                    self.emit_jump(end_lbl);
                }

                self.emit_label(end_lbl);
                Ok(())
            }

            IrStmtKind::While { label, cond, body } => {
                let effective_label = label.as_deref().or(outer_label).map(String::from);
                let cond_lbl = self.new_label();
                let end_lbl = self.new_label();

                self.emit_jump(cond_lbl);
                self.emit_label(cond_lbl);

                self.emit_branch_if_falsy(cond, end_lbl)?;

                self.control_stack.push(ControlFrame::Loop {
                    label: effective_label,
                    break_label: end_lbl,
                    continue_label: cond_lbl,
                    iter_y: None,
                });
                self.emit_stmts(body)?;
                self.control_stack.pop();

                if !self.terminated {
                    self.emit_jump(cond_lbl);
                }
                self.emit_label(end_lbl);
                Ok(())
            }

            IrStmtKind::DoWhile { label, body, cond } => {
                let effective_label = label.as_deref().or(outer_label).map(String::from);
                let body_lbl = self.new_label();
                let cond_lbl = self.new_label();
                let end_lbl = self.new_label();

                self.emit_jump(body_lbl);
                self.emit_label(body_lbl);

                self.control_stack.push(ControlFrame::Loop {
                    label: effective_label,
                    break_label: end_lbl,
                    continue_label: cond_lbl,
                    iter_y: None,
                });
                self.emit_stmts(body)?;
                self.control_stack.pop();

                if !self.terminated {
                    self.emit_jump(cond_lbl);
                }
                self.emit_label(cond_lbl);
                self.emit_branch_if_truthy(cond, body_lbl)?;

                self.emit_label(end_lbl);
                Ok(())
            }

            IrStmtKind::For {
                label,
                init,
                cond,
                update,
                body,
            } => {
                let effective_label = label.as_deref().or(outer_label).map(String::from);
                let cond_lbl = self.new_label();
                let update_lbl = self.new_label();
                let end_lbl = self.new_label();

                self.emit_stmts(init)?;
                if !self.terminated {
                    self.emit_jump(cond_lbl);
                }

                self.emit_label(cond_lbl);
                if let Some(cond_expr) = cond {
                    self.emit_branch_if_falsy(cond_expr, end_lbl)?;
                }

                self.control_stack.push(ControlFrame::Loop {
                    label: effective_label,
                    break_label: end_lbl,
                    continue_label: update_lbl,
                    iter_y: None,
                });
                self.emit_stmts(body)?;
                self.control_stack.pop();

                if !self.terminated {
                    self.emit_jump(update_lbl);
                }
                self.emit_label(update_lbl);
                if let Some(upd_expr) = update {
                    self.emit_expr(upd_expr)?;
                }
                if !self.terminated {
                    self.emit_jump(cond_lbl);
                }

                self.emit_label(end_lbl);
                Ok(())
            }

            IrStmtKind::ForIn {
                label,
                target,
                object,
                body,
            } => {
                let effective_label = label.as_deref().or(outer_label).map(String::from);
                let y_keys = self.alloc_temp();
                let y_key = self.alloc_temp();

                self.emit_expr(object)?;
                self.emit_call_ext("sunbeam_js", "for_in_keys", 1);
                self.emit_move(Operand::X(0), Reg::Y(y_keys));

                let loop_lbl = self.new_label();
                let end_lbl = self.new_label();

                self.emit_jump(loop_lbl);
                self.emit_label(loop_lbl);

                self.emit(Instruction::IsNonemptyList {
                    fail: end_lbl,
                    src: Operand::Y(y_keys),
                });
                self.emit(Instruction::GetList {
                    src: Operand::Y(y_keys),
                    head: Reg::Y(y_key),
                    tail: Reg::Y(y_keys),
                });

                self.emit_assign_y_to_target(target, y_key)?;

                self.control_stack.push(ControlFrame::Loop {
                    label: effective_label,
                    break_label: end_lbl,
                    continue_label: loop_lbl,
                    iter_y: None,
                });
                self.emit_stmts(body)?;
                self.control_stack.pop();

                if !self.terminated {
                    self.emit_jump(loop_lbl);
                }

                self.emit_label(end_lbl);
                self.free_temp(y_key);
                self.free_temp(y_keys);
                Ok(())
            }

            IrStmtKind::ForOf {
                label,
                is_await,
                target,
                iterable,
                body,
            } => {
                let effective_label = label.as_deref().or(outer_label).map(String::from);
                let y_iter = self.alloc_temp();
                let y_val = self.alloc_temp();

                self.emit_expr(iterable)?;
                let get_iter_fn = if *is_await {
                    "get_async_iterator"
                } else {
                    "get_iterator"
                };
                let next_fn = if *is_await {
                    "async_iter_next"
                } else {
                    "iter_next"
                };
                self.emit_call_ext("sunbeam_js", get_iter_fn, 1);
                self.emit_move(Operand::X(0), Reg::Y(y_iter));

                let loop_lbl = self.new_label();
                let end_lbl = self.new_label();

                self.emit_jump(loop_lbl);
                self.emit_label(loop_lbl);

                self.emit_move(Operand::Y(y_iter), Reg::X(0));
                self.emit_call_ext("sunbeam_js", next_fn, 1);
                // Returns `{more, Val}` or `done`
                self.emit(Instruction::IsTaggedTuple {
                    fail: end_lbl,
                    src: Operand::X(0),
                    arity: 2,
                    tag: "more".to_string(),
                });
                self.emit(Instruction::GetTupleElement {
                    src: Operand::X(0),
                    index: 1,
                    dst: Reg::Y(y_val),
                });

                self.emit_assign_y_to_target(target, y_val)?;

                self.control_stack.push(ControlFrame::Loop {
                    label: effective_label,
                    break_label: end_lbl,
                    continue_label: loop_lbl,
                    iter_y: Some(y_iter),
                });
                self.emit_stmts(body)?;
                self.control_stack.pop();

                if !self.terminated {
                    self.emit_jump(loop_lbl);
                }

                self.emit_label(end_lbl);
                self.free_temp(y_val);
                self.free_temp(y_iter);
                Ok(())
            }

            IrStmtKind::Switch {
                label,
                discriminant,
                cases,
            } => self.emit_switch(
                label.as_deref().or(outer_label).map(String::from),
                discriminant,
                cases,
            ),

            IrStmtKind::Labeled { label, body } => {
                // If `body` is a loop or switch, pass the label directly into it so `continue label`
                // and `break label` both target that construct cleanly.
                match &body.kind {
                    IrStmtKind::While { .. }
                    | IrStmtKind::DoWhile { .. }
                    | IrStmtKind::For { .. }
                    | IrStmtKind::ForIn { .. }
                    | IrStmtKind::ForOf { .. }
                    | IrStmtKind::Switch { .. } => {
                        self.emit_line(body.span);
                        self.emit_stmt_kind(&body.kind, Some(label.as_str()))
                    }
                    _ => {
                        let end_lbl = self.new_label();
                        self.control_stack.push(ControlFrame::LabeledBlock {
                            label: label.clone(),
                            break_label: end_lbl,
                        });
                        self.emit_stmt(body)?;
                        self.control_stack.pop();
                        if !self.terminated {
                            self.emit_jump(end_lbl);
                        }
                        self.emit_label(end_lbl);
                        Ok(())
                    }
                }
            }

            IrStmtKind::Break(label) => self.emit_break_or_continue(false, label.as_deref()),

            IrStmtKind::Continue(label) => self.emit_break_or_continue(true, label.as_deref()),

            IrStmtKind::Try {
                body,
                catch,
                finally,
            } => self.emit_try(body, catch.as_ref(), finally.as_deref()),

            IrStmtKind::ExportNamed { name, value } => {
                let y_val = self.alloc_temp();
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::Y(y_val));
                self.emit_load_exports_into_x0();
                self.emit_move(Operand::string(name), Reg::X(1));
                self.emit_move(Operand::Y(y_val), Reg::X(2));
                self.emit_call_ext("sunbeam_js", "set_prop", 3);
                self.free_temp(y_val);
                Ok(())
            }

            IrStmtKind::ExportDefault { value } => {
                let y_val = self.alloc_temp();
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::Y(y_val));
                self.emit_load_exports_into_x0();
                self.emit_move(Operand::string("default"), Reg::X(1));
                self.emit_move(Operand::Y(y_val), Reg::X(2));
                self.emit_call_ext("sunbeam_js", "set_prop", 3);
                self.free_temp(y_val);
                Ok(())
            }

            IrStmtKind::ExportAll { source } => {
                let y_src = self.alloc_temp();
                self.emit_import_source(source);
                self.emit_move(Operand::X(0), Reg::Y(y_src));
                self.emit_load_exports_into_x0();
                self.emit_move(Operand::Y(y_src), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "reexport_all", 2);
                self.free_temp(y_src);
                Ok(())
            }
        }
    }

    fn emit_switch(
        &mut self,
        label: Option<String>,
        discriminant: &IrExpr,
        cases: &[IrSwitchCase],
    ) -> Result<(), CodegenError> {
        let y_disc = self.alloc_temp();
        self.emit_expr(discriminant)?;
        self.emit_move(Operand::X(0), Reg::Y(y_disc));

        let end_lbl = self.new_label();
        let case_labels: Vec<u32> = (0..cases.len()).map(|_| self.new_label()).collect();
        let mut default_idx: Option<usize> = None;

        // Phase 1: evaluate case tests in order and dispatch to matching case body
        for (i, case) in cases.iter().enumerate() {
            if let Some(test_expr) = &case.test {
                self.emit_expr(test_expr)?;
                self.emit_move(Operand::X(0), Reg::X(1));
                self.emit_move(Operand::Y(y_disc), Reg::X(0));
                self.emit_call_ext("sunbeam_js", "strict_eq", 2);
                // Jump to `case_labels[i]` when `x0 =:= true`
                self.emit(Instruction::IsNeExact {
                    fail: case_labels[i],
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
            } else if default_idx.is_none() {
                default_idx = Some(i);
            }
        }

        if let Some(di) = default_idx {
            self.emit_jump(case_labels[di]);
        } else {
            self.emit_jump(end_lbl);
        }

        // Phase 2: emit case bodies sequentially with natural JS fallthrough
        self.control_stack.push(ControlFrame::Switch {
            label,
            break_label: end_lbl,
        });
        for (i, case) in cases.iter().enumerate() {
            self.emit_label(case_labels[i]);
            self.emit_stmts(&case.consequent)?;
        }
        self.control_stack.pop();

        if !self.terminated {
            self.emit_jump(end_lbl);
        }
        self.emit_label(end_lbl);
        self.free_temp(y_disc);
        Ok(())
    }

    /// Emit `try { body } [catch (e) { catch_body }] [finally { fin_body }]` using native BEAM
    /// `try` / `try_end` / `try_case` / `build_stacktrace`.
    fn emit_try(
        &mut self,
        body: &[IrStmt],
        catch: Option<&IrCatchClause>,
        finally: Option<&[IrStmt]>,
    ) -> Result<(), CodegenError> {
        match (catch, finally) {
            (None, None) => self.emit_stmts(body),

            (Some(catch_clause), None) => self.emit_try_catch_only(body, catch_clause),

            (opt_catch, Some(fin_stmts)) => self.emit_try_with_finally(body, opt_catch, fin_stmts),
        }
    }

    fn emit_try_catch_only(
        &mut self,
        body: &[IrStmt],
        catch_clause: &IrCatchClause,
    ) -> Result<(), CodegenError> {
        let y_catch = self.push_try_y();
        let catch_lbl = self.new_label();
        let after_lbl = self.new_label();

        self.emit(Instruction::Try {
            y_reg: y_catch,
            fail: catch_lbl,
        });

        self.control_stack.push(ControlFrame::TryCatch { y_catch });
        self.emit_stmts(body)?;
        self.control_stack.pop();
        self.pop_try_y();

        if !self.terminated {
            self.emit(Instruction::TryEnd { y_reg: y_catch });
            self.emit_move(Operand::Nil, Reg::Y(y_catch));
            self.emit_jump(after_lbl);
        }

        self.emit_label(catch_lbl);
        self.emit(Instruction::TryCase { y_reg: y_catch });
        self.emit_move(Operand::Nil, Reg::Y(y_catch));

        // Convert raw catchstate in x2 into Erlang stacktrace list via `build_stacktrace`,
        // then call `sunbeam_rt:catch_error(Class, Reason, Stack)`.
        let y_cls = self.alloc_temp();
        let y_rsn = self.alloc_temp();
        self.emit_move(Operand::X(0), Reg::Y(y_cls));
        self.emit_move(Operand::X(1), Reg::Y(y_rsn));
        self.emit_move(Operand::X(2), Reg::X(0));
        self.emit(Instruction::BuildStacktrace);
        self.emit_move(Operand::X(0), Reg::X(2));
        self.emit_move(Operand::Y(y_cls), Reg::X(0));
        self.emit_move(Operand::Y(y_rsn), Reg::X(1));
        self.emit_call_ext("sunbeam_rt", "catch_error", 3);
        self.free_temp(y_rsn);
        self.free_temp(y_cls);

        if let Some(binding_local) = catch_clause.binding {
            let y_bind = self.local_y(binding_local)?;
            if catch_clause.is_cell {
                self.emit_call_ext("sunbeam_rt", "cell_new", 1);
            }
            self.emit_move(Operand::X(0), Reg::Y(y_bind));
        }

        self.emit_stmts(&catch_clause.body)?;
        if !self.terminated {
            self.emit_jump(after_lbl);
        }

        self.emit_label(after_lbl);
        Ok(())
    }

    fn emit_try_with_finally(
        &mut self,
        body: &[IrStmt],
        opt_catch: Option<&IrCatchClause>,
        fin_stmts: &[IrStmt],
    ) -> Result<(), CodegenError> {
        let y_fin_catch = self.push_try_y();
        let y_mode = self.alloc_temp();
        let y_ret = self.alloc_temp();
        let y_exc_cls = self.alloc_temp();
        let y_exc_rsn = self.alloc_temp();
        let y_exc_stk = self.alloc_temp();

        let fin_exc_lbl = self.new_label();
        let fin_body_lbl = self.new_label();
        let after_lbl = self.new_label();

        self.emit(Instruction::Try {
            y_reg: y_fin_catch,
            fail: fin_exc_lbl,
        });

        self.control_stack.push(ControlFrame::TryFinally {
            y_catch: y_fin_catch,
            y_mode,
            y_ret,
            finally_label: fin_body_lbl,
            exits: Vec::new(),
        });

        // Emit inner `try { body } [catch { ... }]`
        if let Some(catch_clause) = opt_catch {
            self.emit_try_catch_only(body, catch_clause)?;
        } else {
            self.emit_stmts(body)?;
        }

        // Normal completion of try/catch -> close outer try handler, mode = 0, jump to finally
        if !self.terminated {
            self.emit(Instruction::TryEnd { y_reg: y_fin_catch });
            self.emit_move(Operand::Nil, Reg::Y(y_fin_catch));
            self.emit_move(Operand::Int(0), Reg::Y(y_mode));
            self.emit_jump(fin_body_lbl);
        }

        // Pop the TryFinally frame and extract any registered break/continue exits
        let exits: Vec<PendingExit> = match self.control_stack.pop() {
            Some(ControlFrame::TryFinally { exits, .. }) => exits,
            _ => unreachable!(),
        };
        self.pop_try_y();

        // Uncaught exception handler for `finally`: capture {Class, Reason, Stack}, mode = 2
        self.emit_label(fin_exc_lbl);
        self.emit(Instruction::TryCase { y_reg: y_fin_catch });
        self.emit_move(Operand::Nil, Reg::Y(y_fin_catch));
        self.emit_move(Operand::X(0), Reg::Y(y_exc_cls));
        self.emit_move(Operand::X(1), Reg::Y(y_exc_rsn));
        self.emit_move(Operand::X(2), Reg::X(0));
        self.emit(Instruction::BuildStacktrace);
        self.emit_move(Operand::X(0), Reg::Y(y_exc_stk));
        self.emit_move(Operand::Int(2), Reg::Y(y_mode));
        self.emit_jump(fin_body_lbl);

        // Execute `finally` body (outside the TryFinally frame, so return/break/continue/throw
        // inside `finally` naturally overrides any pending completion!)
        self.emit_label(fin_body_lbl);
        self.emit_stmts(fin_stmts)?;

        // If `finally` completes normally, resume the pending completion recorded in `y_mode`:
        //   0 -> normal fallthrough to `after_lbl`
        //   1 -> return `y_ret`
        //   2 -> rethrow (y_exc_cls, y_exc_rsn, y_exc_stk)
        //   3+k -> pending break/continue `exits[k]`
        if !self.terminated {
            let not_normal_lbl = self.new_label();
            self.emit(Instruction::IsEqExact {
                fail: not_normal_lbl,
                a: Operand::Y(y_mode),
                b: Operand::Int(0),
            });
            self.emit_jump(after_lbl);

            self.emit_label(not_normal_lbl);
            let not_ret_lbl = self.new_label();
            self.emit(Instruction::IsEqExact {
                fail: not_ret_lbl,
                a: Operand::Y(y_mode),
                b: Operand::Int(1),
            });
            self.emit_return_from_y(y_ret);

            self.emit_label(not_ret_lbl);
            let not_rethrow_lbl = self.new_label();
            self.emit(Instruction::IsEqExact {
                fail: not_rethrow_lbl,
                a: Operand::Y(y_mode),
                b: Operand::Int(2),
            });
            self.emit_move(Operand::Y(y_exc_cls), Reg::X(0));
            self.emit_move(Operand::Y(y_exc_rsn), Reg::X(1));
            self.emit_move(Operand::Y(y_exc_stk), Reg::X(2));
            self.emit_call_ext("sunbeam_rt", "rethrow", 3);
            self.emit_jump(after_lbl);

            self.emit_label(not_rethrow_lbl);
            for (k, exit) in exits.iter().enumerate() {
                let next_exit_lbl = self.new_label();
                self.emit(Instruction::IsEqExact {
                    fail: next_exit_lbl,
                    a: Operand::Y(y_mode),
                    b: Operand::Int(3 + k as i64),
                });
                match exit {
                    PendingExit::Break(lbl) => {
                        self.emit_break_or_continue(false, lbl.as_deref())?;
                    }
                    PendingExit::Continue(lbl) => {
                        self.emit_break_or_continue(true, lbl.as_deref())?;
                    }
                }
                self.emit_label(next_exit_lbl);
            }
            if !self.terminated {
                self.emit_jump(after_lbl);
            }
        }

        self.emit_label(after_lbl);
        self.free_temp(y_exc_stk);
        self.free_temp(y_exc_rsn);
        self.free_temp(y_exc_cls);
        self.free_temp(y_ret);
        self.free_temp(y_mode);
        Ok(())
    }

    /// Load the current module's exports object into `x0`.
    pub(crate) fn emit_load_exports_into_x0(&mut self) {
        if let Some(ye) = self.y_exports {
            self.emit_move(Operand::Y(ye), Reg::X(0));
        } else {
            let mod_atom = self.module.module_atom.clone();
            self.emit_move(Operand::atom(mod_atom), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "module_exports", 1);
        }
    }

    /// Load the current module's `module` object into `x0`.
    pub(crate) fn emit_load_module_into_x0(&mut self) {
        if let Some(ym) = self.y_module {
            self.emit_move(Operand::Y(ym), Reg::X(0));
        } else {
            let mod_atom = self.module.module_atom.clone();
            self.emit_move(Operand::atom(mod_atom), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "module_object", 1);
        }
    }
}
