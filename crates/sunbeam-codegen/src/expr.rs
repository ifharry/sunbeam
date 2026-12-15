//! Expression, operator, closure, class, call, and assignment lowering (`IrExpr` -> BEAM bytecode).

use sunbeam_beam::{AllocItem, EtfTerm, Instruction, Operand, Reg};
use sunbeam_ir::{
    BinaryOp, CaptureSource, ClassMemberKind, FuncId, ImportSource, IrArrayElem, IrAssignTarget,
    IrCallArg, IrClassMember, IrExpr, IrExprKind, IrObjProp, IrOptionalOp, LogicalOp, UnaryOp,
    UpdateOp,
};

use crate::CodegenError;
use crate::func::{FuncCompiler, js_float_operand};

/// Evaluated left-hand side address for compound/logical assignments and updates so
/// object/property subexpressions are evaluated strictly ONCE (JS spec requirement).
enum EvaluatedTarget {
    Local(u32),
    CellLocal(u32),
    Capture(u32),
    CellCapture(u32),
    Global(String),
    Member {
        y_obj: u32,
        y_prop: u32,
    },
    PrivateMember {
        y_obj: u32,
        brand: String,
        field: String,
    },
    SuperMember {
        y_super: u32,
        y_prop: u32,
    },
    Discard,
}

impl<'a> FuncCompiler<'a> {
    /// If `expr` is a compile-time constant representable directly in `LitT`, return its `EtfTerm`.
    fn try_const_etf(expr: &IrExpr) -> Option<EtfTerm> {
        match &expr.kind {
            IrExprKind::Undefined => Some(EtfTerm::Atom("undefined".into())),
            IrExprKind::Null => Some(EtfTerm::Atom("null".into())),
            IrExprKind::Bool(b) => Some(EtfTerm::Atom(if *b { "true" } else { "false" }.into())),
            IrExprKind::Int(n) => Some(EtfTerm::Integer(*n)),
            IrExprKind::Float(f) => {
                if f.is_nan() {
                    Some(EtfTerm::Tuple(vec![
                        EtfTerm::Atom("ts_num".into()),
                        EtfTerm::Atom("nan".into()),
                    ]))
                } else if f.is_infinite() {
                    let tag = if f.is_sign_positive() {
                        "inf"
                    } else {
                        "neg_inf"
                    };
                    Some(EtfTerm::Tuple(vec![
                        EtfTerm::Atom("ts_num".into()),
                        EtfTerm::Atom(tag.into()),
                    ]))
                } else {
                    Some(EtfTerm::Float(*f))
                }
            }
            IrExprKind::String(s) => Some(EtfTerm::utf8_binary(s)),
            IrExprKind::BigInt(digits) => EtfTerm::bigint_from_str(digits).ok().map(|i| {
                EtfTerm::Tuple(vec![EtfTerm::Atom("ts_bigint".into()), i])
            }),
            _ => None,
        }
    }

    /// If `expr` is a side-effect-free value already directly representable as a BEAM `Operand`
    /// (literal, `this`, non-cell local, or non-cell capture), return it without allocating a temp Y slot.
    pub(crate) fn try_simple_operand(&self, expr: &IrExpr) -> Option<Operand> {
        match &expr.kind {
            IrExprKind::Undefined => Some(Operand::atom("undefined")),
            IrExprKind::Null => Some(Operand::atom("null")),
            IrExprKind::Bool(b) => Some(Operand::atom(if *b { "true" } else { "false" })),
            IrExprKind::Int(n) => Some(Operand::Int(*n)),
            IrExprKind::Float(f) => Some(js_float_operand(*f)),
            IrExprKind::String(s) => Some(Operand::string(s)),
            IrExprKind::This => Some(Operand::Y(self.y_this)),
            IrExprKind::Local(id) => self.local_y(*id).ok().map(Operand::Y),
            IrExprKind::Capture(id) => self.capture_y(*id).ok().map(Operand::Y),
            _ => None,
        }
    }

    /// True if `expr` is guaranteed to evaluate to a BEAM boolean (`true` | `false`).
    pub(crate) fn is_known_bool(expr: &IrExpr) -> bool {
        match &expr.kind {
            IrExprKind::Bool(_)
            | IrExprKind::Delete { .. }
            | IrExprKind::Unary {
                op: UnaryOp::LogNot,
                ..
            } => true,
            IrExprKind::Binary { op, .. } => matches!(
                op,
                BinaryOp::Eq
                    | BinaryOp::Neq
                    | BinaryOp::StrictEq
                    | BinaryOp::StrictNeq
                    | BinaryOp::Lt
                    | BinaryOp::Lte
                    | BinaryOp::Gt
                    | BinaryOp::Gte
                    | BinaryOp::In
                    | BinaryOp::Instanceof
            ),
            _ => false,
        }
    }

    /// True if `expr` is a compile-time JS atom (`undefined`, `null`, `true`, `false`) whose
    /// `===` comparison is 100% equivalent to BEAM `=:=`.
    fn exact_atom_operand(expr: &IrExpr) -> Option<Operand> {
        match &expr.kind {
            IrExprKind::Undefined => Some(Operand::atom("undefined")),
            IrExprKind::Null => Some(Operand::atom("null")),
            IrExprKind::Bool(true) => Some(Operand::atom("true")),
            IrExprKind::Bool(false) => Some(Operand::atom("false")),
            _ => None,
        }
    }

    /// Emit code jumping to `nullish_lbl` if `val` is `undefined` or `null` (inline, zero calls!).
    fn emit_jump_if_nullish(&mut self, val: Operand, nullish_lbl: u32) {
        self.emit(Instruction::IsNeExact {
            fail: nullish_lbl,
            a: val.clone(),
            b: Operand::atom("undefined"),
        });
        self.emit(Instruction::IsNeExact {
            fail: nullish_lbl,
            a: val,
            b: Operand::atom("null"),
        });
    }

    /// Emit code jumping to `not_nullish_lbl` if `val` is NEITHER `undefined` NOR `null`.
    fn emit_jump_if_not_nullish(&mut self, val: Operand, not_nullish_lbl: u32) {
        let is_nullish_lbl = self.new_label();
        self.emit_jump_if_nullish(val, is_nullish_lbl);
        self.emit_jump(not_nullish_lbl);
        self.emit_label(is_nullish_lbl);
    }

    /// Evaluate `(left, right)` leaving `left` in `x0` and `right` in `x1`, avoiding temp Y spills
    /// whenever `right` is a side-effect-free simple operand.
    fn emit_pair_into_x0_x1(&mut self, left: &IrExpr, right: &IrExpr) -> Result<(), CodegenError> {
        if let Some(rhs_op) = self.try_simple_operand(right) {
            self.emit_expr(left)?;
            self.emit_move(rhs_op, Reg::X(1));
        } else {
            let y_left = self.alloc_temp();
            self.emit_expr(left)?;
            self.emit_move(Operand::X(0), Reg::Y(y_left));
            self.emit_expr(right)?;
            self.emit_move(Operand::X(0), Reg::X(1));
            self.emit_move(Operand::Y(y_left), Reg::X(0));
            self.free_temp(y_left);
        }
        Ok(())
    }

    /// Guard that `reg` is a BEAM integer in safe add/sub input range `[-2^52 + 1, 2^52 - 1]`
    /// so `a ± b` is mathematically guaranteed exact in IEEE-754 double (`<= 2^53 - 1`).
    fn emit_guard_safe_add_int(&mut self, fail: u32, reg: Operand) {
        self.emit(Instruction::IsInteger {
            fail,
            src: reg.clone(),
        });
        self.emit(Instruction::IsGe {
            fail,
            a: reg.clone(),
            b: Operand::Int(-4_503_599_627_370_495),
        });
        self.emit(Instruction::IsLt {
            fail,
            a: reg,
            b: Operand::Int(4_503_599_627_370_496),
        });
    }

    /// Guard that `reg` is a BEAM integer in safe mul input range `[-2^26 + 1, 2^26 - 1]`
    /// so `a * b` is mathematically guaranteed exact in IEEE-754 double (`<= 2^52`).
    fn emit_guard_safe_mul_int(&mut self, fail: u32, reg: Operand) {
        self.emit(Instruction::IsInteger {
            fail,
            src: reg.clone(),
        });
        self.emit(Instruction::IsGe {
            fail,
            a: reg.clone(),
            b: Operand::Int(-67_108_863),
        });
        self.emit(Instruction::IsLt {
            fail,
            a: reg,
            b: Operand::Int(67_108_864),
        });
    }

    /// Sign-extend an unsigned 32-bit integer (`0..=0xFFFF_FFFF`) in `x0` to signed int32 (`-2^31..=2^31-1`).
    fn emit_sign_extend_u32_x0(&mut self) {
        let done_lbl = self.new_label();
        self.emit(Instruction::IsGe {
            fail: done_lbl,
            a: Operand::X(0),
            b: Operand::Int(0x8000_0000),
        });
        self.emit(Instruction::GcBif2 {
            fail: 0,
            live: 1,
            bif: "-".to_string(),
            arg1: Operand::X(0),
            arg2: Operand::Int(0x1_0000_0000),
            dst: Reg::X(0),
        });
        self.emit_label(done_lbl);
    }

    /// Try to emit an inline BEAM JIT fast path for `Math.<method>(...)` when `object` is
    /// `Global("Math")` and arguments are non-spread integers. Returns `Ok(true)` if handled.
    fn try_emit_inline_math_call(
        &mut self,
        object: &IrExpr,
        property: &IrExpr,
        args: &[IrCallArg],
    ) -> Result<bool, CodegenError> {
        let IrExprKind::Global(gname) = &object.kind else {
            return Ok(false);
        };
        if gname != "Math" {
            return Ok(false);
        }
        let IrExprKind::String(method) = &property.kind else {
            return Ok(false);
        };

        match (method.as_str(), args) {
            // Math.imul(a, b): exact 32-bit signed integer multiplication
            ("imul", [IrCallArg::Expr(a), IrCallArg::Expr(b)]) => {
                self.emit_pair_into_x0_x1(a, b)?;
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "*".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 1,
                    bif: "band".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::Int(0xFFFF_FFFF),
                    dst: Reg::X(0),
                });
                self.emit_sign_extend_u32_x0();
                self.emit_jump(done_lbl);

                self.emit_label(slow_lbl);
                let y_a = self.alloc_temp();
                let y_b = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_a));
                self.emit_move(Operand::X(1), Reg::Y(y_b));
                self.emit_move(Operand::string("Math"), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "get_global", 1);
                let y_math = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_math));
                self.emit_list_from_operands_into(&[Operand::Y(y_a), Operand::Y(y_b)], Reg::X(2));
                self.emit_move(Operand::Y(y_math), Reg::X(0));
                self.emit_move(Operand::string("imul"), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "call_method", 3);
                self.free_temp(y_math);
                self.free_temp(y_b);
                self.free_temp(y_a);

                self.emit_label(done_lbl);
                Ok(true)
            }

            // Math.abs(x): integer fast path via `erlang:abs/1`
            ("abs", [IrCallArg::Expr(a)]) => {
                self.emit_expr(a)?;
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::GcBif1 {
                    fail: 0,
                    live: 1,
                    bif: "abs".to_string(),
                    arg: Operand::X(0),
                    dst: Reg::X(0),
                });
                self.emit_jump(done_lbl);

                self.emit_label(slow_lbl);
                let y_a = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_a));
                self.emit_move(Operand::string("Math"), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "get_global", 1);
                let y_math = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_math));
                self.emit_list_from_operands_into(&[Operand::Y(y_a)], Reg::X(2));
                self.emit_move(Operand::Y(y_math), Reg::X(0));
                self.emit_move(Operand::string("abs"), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "call_method", 3);
                self.free_temp(y_math);
                self.free_temp(y_a);

                self.emit_label(done_lbl);
                Ok(true)
            }

            // Math.floor/ceil/trunc/round(x): identity no-op for integers!
            ("floor" | "ceil" | "trunc" | "round", [IrCallArg::Expr(a)]) => {
                self.emit_expr(a)?;
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit_jump(done_lbl);

                self.emit_label(slow_lbl);
                let y_a = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_a));
                self.emit_move(Operand::string("Math"), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "get_global", 1);
                let y_math = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_math));
                self.emit_list_from_operands_into(&[Operand::Y(y_a)], Reg::X(2));
                self.emit_move(Operand::Y(y_math), Reg::X(0));
                self.emit_move(Operand::string(method), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "call_method", 3);
                self.free_temp(y_math);
                self.free_temp(y_a);

                self.emit_label(done_lbl);
                Ok(true)
            }

            // Math.min(a, b) / Math.max(a, b): 2-arg integer fast path
            ("min" | "max", [IrCallArg::Expr(a), IrCallArg::Expr(b)]) => {
                let is_min = method == "min";
                self.emit_pair_into_x0_x1(a, b)?;
                let slow_lbl = self.new_label();
                let take_x1_lbl = self.new_label();
                let done_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                if is_min {
                    self.emit(Instruction::IsLt {
                        fail: take_x1_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                } else {
                    self.emit(Instruction::IsGe {
                        fail: take_x1_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                }
                self.emit_jump(done_lbl);

                self.emit_label(take_x1_lbl);
                self.emit_move(Operand::X(1), Reg::X(0));
                self.emit_jump(done_lbl);

                self.emit_label(slow_lbl);
                let y_a = self.alloc_temp();
                let y_b = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_a));
                self.emit_move(Operand::X(1), Reg::Y(y_b));
                self.emit_move(Operand::string("Math"), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "get_global", 1);
                let y_math = self.alloc_temp();
                self.emit_move(Operand::X(0), Reg::Y(y_math));
                self.emit_list_from_operands_into(&[Operand::Y(y_a), Operand::Y(y_b)], Reg::X(2));
                self.emit_move(Operand::Y(y_math), Reg::X(0));
                self.emit_move(Operand::string(method), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "call_method", 3);
                self.free_temp(y_math);
                self.free_temp(y_b);
                self.free_temp(y_a);

                self.emit_label(done_lbl);
                Ok(true)
            }

            _ => Ok(false),
        }
    }

    /// Try to emit an inline BEAM JIT fast path for `Array.isArray(x)` (100% Proxy-safe!).
    fn try_emit_inline_array_is_array(
        &mut self,
        object: &IrExpr,
        property: &IrExpr,
        args: &[IrCallArg],
    ) -> Result<bool, CodegenError> {
        let IrExprKind::Global(gname) = &object.kind else {
            return Ok(false);
        };
        if gname != "Array" {
            return Ok(false);
        }
        let IrExprKind::String(method) = &property.kind else {
            return Ok(false);
        };
        if method != "isArray" {
            return Ok(false);
        }
        let [IrCallArg::Expr(arg)] = args else {
            return Ok(false);
        };

        self.emit_expr(arg)?;
        let not_arr = self.new_label();
        let ret_false = self.new_label();
        let done = self.new_label();

        self.emit(Instruction::IsTaggedTuple {
            fail: not_arr,
            src: Operand::X(0),
            arity: 2,
            tag: "ts_arr".to_string(),
        });
        self.emit_move(Operand::atom("true"), Reg::X(0));
        self.emit_jump(done);

        self.emit_label(not_arr);
        // Only proxies can wrap arrays; everything else is definitely `false`!
        self.emit(Instruction::IsTaggedTuple {
            fail: ret_false,
            src: Operand::X(0),
            arity: 2,
            tag: "ts_proxy".to_string(),
        });
        let y_a = self.alloc_temp();
        self.emit_move(Operand::X(0), Reg::Y(y_a));
        self.emit_move(Operand::string("Array"), Reg::X(0));
        self.emit_call_ext("sunbeam_rt", "get_global", 1);
        let y_arr_ctor = self.alloc_temp();
        self.emit_move(Operand::X(0), Reg::Y(y_arr_ctor));
        self.emit_list_from_operands_into(&[Operand::Y(y_a)], Reg::X(2));
        self.emit_move(Operand::Y(y_arr_ctor), Reg::X(0));
        self.emit_move(Operand::string("isArray"), Reg::X(1));
        self.emit_call_ext("sunbeam_rt", "call_method", 3);
        self.free_temp(y_arr_ctor);
        self.free_temp(y_a);
        self.emit_jump(done);

        self.emit_label(ret_false);
        self.emit_move(Operand::atom("false"), Reg::X(0));
        self.emit_label(done);
        Ok(true)
    }

    /// Guard that `reg` is a BEAM integer in signed 32-bit range `[-2147483648, 2147483647]`.
    fn emit_guard_int32(&mut self, fail: u32, reg: Operand) {
        self.emit(Instruction::IsInteger {
            fail,
            src: reg.clone(),
        });
        self.emit(Instruction::IsGe {
            fail,
            a: reg.clone(),
            b: Operand::Int(-2_147_483_648),
        });
        self.emit(Instruction::IsLt {
            fail,
            a: reg,
            b: Operand::Int(2_147_483_648),
        });
    }

    /// Guard that `reg` is a BEAM integer in shift-count range `[0, 31]`.
    fn emit_guard_shift32(&mut self, fail: u32, reg: Operand) {
        self.emit(Instruction::IsInteger {
            fail,
            src: reg.clone(),
        });
        self.emit(Instruction::IsGe {
            fail,
            a: reg.clone(),
            b: Operand::Int(0),
        });
        self.emit(Instruction::IsLt {
            fail,
            a: reg,
            b: Operand::Int(32),
        });
    }

    /// Evaluate `cond` and jump to `false_lbl` if falsy, falling through if truthy.
    pub(crate) fn emit_branch_if_falsy(
        &mut self,
        cond: &IrExpr,
        false_lbl: u32,
    ) -> Result<(), CodegenError> {
        if self.terminated {
            return Ok(());
        }
        self.emit_line(cond.span);
        match &cond.kind {
            IrExprKind::Bool(true) => Ok(()),
            IrExprKind::Bool(false) | IrExprKind::Undefined | IrExprKind::Null => {
                self.emit_jump(false_lbl);
                Ok(())
            }
            IrExprKind::Unary {
                op: UnaryOp::LogNot,
                operand,
            } => self.emit_branch_if_truthy(operand, false_lbl),
            IrExprKind::Binary {
                op: op @ (BinaryOp::Lt | BinaryOp::Lte | BinaryOp::Gt | BinaryOp::Gte),
                left,
                right,
            } => {
                self.emit_pair_into_x0_x1(left, right)?;
                let slow_lbl = self.new_label();
                let true_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                match op {
                    BinaryOp::Lt => self.emit(Instruction::IsLt {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    }),
                    BinaryOp::Gte => self.emit(Instruction::IsGe {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    }),
                    BinaryOp::Gt => self.emit(Instruction::IsLt {
                        fail: false_lbl,
                        a: Operand::X(1),
                        b: Operand::X(0),
                    }),
                    BinaryOp::Lte => self.emit(Instruction::IsGe {
                        fail: false_lbl,
                        a: Operand::X(1),
                        b: Operand::X(0),
                    }),
                    _ => unreachable!(),
                }
                self.emit_jump(true_lbl);

                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(*op);
                self.emit(Instruction::IsEqExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit_label(true_lbl);
                Ok(())
            }
            IrExprKind::Binary {
                op: op @ (BinaryOp::StrictEq | BinaryOp::StrictNeq),
                left,
                right,
            } => {
                let is_eq = *op == BinaryOp::StrictEq;
                if let Some(atom_op) = Self::exact_atom_operand(right) {
                    self.emit_expr(left)?;
                    if is_eq {
                        self.emit(Instruction::IsEqExact {
                            fail: false_lbl,
                            a: Operand::X(0),
                            b: atom_op,
                        });
                    } else {
                        self.emit(Instruction::IsNeExact {
                            fail: false_lbl,
                            a: Operand::X(0),
                            b: atom_op,
                        });
                    }
                    return Ok(());
                }
                if let Some(atom_op) = Self::exact_atom_operand(left) {
                    self.emit_expr(right)?;
                    if is_eq {
                        self.emit(Instruction::IsEqExact {
                            fail: false_lbl,
                            a: Operand::X(0),
                            b: atom_op,
                        });
                    } else {
                        self.emit(Instruction::IsNeExact {
                            fail: false_lbl,
                            a: Operand::X(0),
                            b: atom_op,
                        });
                    }
                    return Ok(());
                }

                self.emit_pair_into_x0_x1(left, right)?;
                let try_bin_lbl = self.new_label();
                let slow_lbl = self.new_label();
                let true_lbl = self.new_label();

                // Fast path 1: both integers
                self.emit(Instruction::IsInteger {
                    fail: try_bin_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                if is_eq {
                    self.emit(Instruction::IsEqExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                } else {
                    self.emit(Instruction::IsNeExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                }
                self.emit_jump(true_lbl);

                // Fast path 2: both binaries (JS strings)
                self.emit_label(try_bin_lbl);
                self.emit(Instruction::IsBinary {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsBinary {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                if is_eq {
                    self.emit(Instruction::IsEqExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                } else {
                    self.emit(Instruction::IsNeExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                }
                self.emit_jump(true_lbl);

                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(*op);
                self.emit(Instruction::IsEqExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit_label(true_lbl);
                Ok(())
            }
            _ if Self::is_known_bool(cond) => {
                self.emit_expr(cond)?;
                self.emit(Instruction::IsEqExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                Ok(())
            }
            _ => {
                self.emit_expr(cond)?;
                let true_lbl = self.new_label();
                // Fast-path common booleans, nullish, and 0 without calling `sunbeam_js:to_bool/1`
                self.emit(Instruction::IsNeExact {
                    fail: true_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("false"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("undefined"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("null"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::Int(0),
                });
                self.emit_call_ext("sunbeam_js", "to_bool", 1);
                self.emit(Instruction::IsEqExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit_label(true_lbl);
                Ok(())
            }
        }
    }

    /// Evaluate `cond` and jump to `true_lbl` if truthy, falling through if falsy.
    pub(crate) fn emit_branch_if_truthy(
        &mut self,
        cond: &IrExpr,
        true_lbl: u32,
    ) -> Result<(), CodegenError> {
        if self.terminated {
            return Ok(());
        }
        self.emit_line(cond.span);
        match &cond.kind {
            IrExprKind::Bool(true) => {
                self.emit_jump(true_lbl);
                Ok(())
            }
            IrExprKind::Bool(false) | IrExprKind::Undefined | IrExprKind::Null => Ok(()),
            IrExprKind::Unary {
                op: UnaryOp::LogNot,
                operand,
            } => self.emit_branch_if_falsy(operand, true_lbl),
            IrExprKind::Binary {
                op: op @ (BinaryOp::Lt | BinaryOp::Lte | BinaryOp::Gt | BinaryOp::Gte),
                left,
                right,
            } => {
                // Invert comparison to reuse direct integer fast path
                let inv = match op {
                    BinaryOp::Lt => BinaryOp::Gte,
                    BinaryOp::Gte => BinaryOp::Lt,
                    BinaryOp::Gt => BinaryOp::Lte,
                    BinaryOp::Lte => BinaryOp::Gt,
                    _ => unreachable!(),
                };
                self.emit_pair_into_x0_x1(left, right)?;
                let slow_lbl = self.new_label();
                let false_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                match inv {
                    BinaryOp::Lt => self.emit(Instruction::IsLt {
                        fail: true_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    }),
                    BinaryOp::Gte => self.emit(Instruction::IsGe {
                        fail: true_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    }),
                    BinaryOp::Gt => self.emit(Instruction::IsLt {
                        fail: true_lbl,
                        a: Operand::X(1),
                        b: Operand::X(0),
                    }),
                    BinaryOp::Lte => self.emit(Instruction::IsGe {
                        fail: true_lbl,
                        a: Operand::X(1),
                        b: Operand::X(0),
                    }),
                    _ => unreachable!(),
                }
                self.emit_jump(false_lbl);

                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(*op);
                self.emit(Instruction::IsNeExact {
                    fail: true_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit_label(false_lbl);
                Ok(())
            }
            _ if Self::is_known_bool(cond) => {
                self.emit_expr(cond)?;
                self.emit(Instruction::IsNeExact {
                    fail: true_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                Ok(())
            }
            _ => {
                self.emit_expr(cond)?;
                let false_lbl = self.new_label();
                self.emit(Instruction::IsNeExact {
                    fail: true_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("false"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("undefined"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("null"),
                });
                self.emit(Instruction::IsNeExact {
                    fail: false_lbl,
                    a: Operand::X(0),
                    b: Operand::Int(0),
                });
                self.emit_call_ext("sunbeam_js", "to_bool", 1);
                self.emit(Instruction::IsNeExact {
                    fail: true_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
                self.emit_label(false_lbl);
                Ok(())
            }
        }
    }

    /// Evaluate `expr` leaving its resulting `JsVal` in `x0`.
    pub(crate) fn emit_expr(&mut self, expr: &IrExpr) -> Result<(), CodegenError> {
        if self.terminated {
            return Ok(());
        }
        self.emit_line(expr.span);

        match &expr.kind {
            // --- Literals ---
            IrExprKind::Undefined => {
                self.emit_move(Operand::atom("undefined"), Reg::X(0));
            }
            IrExprKind::Null => {
                self.emit_move(Operand::atom("null"), Reg::X(0));
            }
            IrExprKind::Bool(b) => {
                self.emit_move(Operand::atom(if *b { "true" } else { "false" }), Reg::X(0));
            }
            IrExprKind::Int(n) => {
                self.emit_move(Operand::Int(*n), Reg::X(0));
            }
            IrExprKind::Float(f) => {
                self.emit_move(js_float_operand(*f), Reg::X(0));
            }
            IrExprKind::String(s) => {
                self.emit_move(Operand::string(s), Reg::X(0));
            }
            IrExprKind::BigInt(digits) => {
                if let Ok(etf_int) = EtfTerm::bigint_from_str(digits) {
                    self.emit_move(
                        Operand::Literal(EtfTerm::Tuple(vec![
                            EtfTerm::Atom("ts_bigint".into()),
                            etf_int,
                        ])),
                        Reg::X(0),
                    );
                } else {
                    self.emit_move(Operand::string(digits), Reg::X(0));
                    self.emit_call_ext("sunbeam_js", "new_bigint", 1);
                }
            }
            IrExprKind::RegExp { pattern, flags } => {
                self.emit_move(Operand::string(pattern), Reg::X(0));
                self.emit_move(Operand::string(flags), Reg::X(1));
                self.emit_call_ext("sunbeam_js", "new_regexp", 2);
            }
            IrExprKind::JsonLiteral(raw_json) => {
                self.emit_move(Operand::string(raw_json), Reg::X(0));
                self.emit_call_ext("sunbeam_js", "json_parse", 1);
            }

            // --- Scope & special bindings ---
            IrExprKind::This => {
                self.emit_move(Operand::Y(self.y_this), Reg::X(0));
            }
            IrExprKind::NewTarget => {
                self.emit_call_ext("sunbeam_rt", "new_target", 0);
            }
            IrExprKind::Arguments => {
                self.emit_materialize_arguments_into_x0();
            }
            IrExprKind::ImportMetaUrl => {
                let path = self.module.source_path.clone();
                self.emit_move(Operand::string(path), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "meta_url", 1);
            }
            IrExprKind::ModuleObject => {
                self.emit_load_module_into_x0();
            }
            IrExprKind::ExportsObject => {
                self.emit_load_exports_into_x0();
            }
            IrExprKind::RequireFunction => {
                let mod_atom = self.module.module_atom.clone();
                self.emit_move(Operand::atom(mod_atom), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cjs_require_fn", 1);
            }
            IrExprKind::CjsFilename => {
                let mod_atom = self.module.module_atom.clone();
                self.emit_move(Operand::atom(mod_atom), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cjs_filename", 1);
            }
            IrExprKind::CjsDirname => {
                let mod_atom = self.module.module_atom.clone();
                self.emit_move(Operand::atom(mod_atom), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cjs_dirname", 1);
            }
            IrExprKind::Local(id) => {
                let y = self.local_y(*id)?;
                self.emit_move(Operand::Y(y), Reg::X(0));
            }
            IrExprKind::CellLocal(id) => {
                let y = self.local_y(*id)?;
                self.emit_move(Operand::Y(y), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cell_get", 1);
            }
            IrExprKind::Capture(id) => {
                let y = self.capture_y(*id)?;
                self.emit_move(Operand::Y(y), Reg::X(0));
            }
            IrExprKind::CellCapture(id) => {
                let y = self.capture_y(*id)?;
                self.emit_move(Operand::Y(y), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cell_get", 1);
            }
            IrExprKind::Global(name) => {
                self.emit_move(Operand::string(name), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "get_global", 1);
            }
            IrExprKind::TypeofGlobal(name) => {
                self.emit_move(Operand::string(name), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "typeof_global", 1);
            }

            // --- Module imports ---
            IrExprKind::Import(source) => {
                self.emit_import_source(source);
            }
            IrExprKind::DynamicImport(spec_expr) => {
                self.emit_expr(spec_expr)?;
                let mod_atom = self.module.module_atom.clone();
                self.emit_move(Operand::atom(mod_atom), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "dynamic_import", 2);
            }
            IrExprKind::Require(spec_expr) => {
                self.emit_expr(spec_expr)?;
                let mod_atom = self.module.module_atom.clone();
                self.emit_move(Operand::atom(mod_atom), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "cjs_require", 2);
            }
            IrExprKind::RequireResolve(spec_expr) => {
                self.emit_expr(spec_expr)?;
                let mod_atom = self.module.module_atom.clone();
                self.emit_move(Operand::atom(mod_atom), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "cjs_resolve", 2);
            }

            // --- Closures & classes ---
            IrExprKind::MakeClosure { func_id, captures } => {
                self.emit_make_closure(*func_id, captures)?;
            }
            IrExprKind::Class {
                name,
                super_class,
                ctor,
                ctor_captures,
                members,
                static_init,
                static_init_captures,
            } => {
                self.emit_class(
                    name,
                    super_class.as_deref(),
                    *ctor,
                    ctor_captures,
                    members,
                    *static_init,
                    static_init_captures,
                )?;
            }

            // --- Compound literals ---
            IrExprKind::Array(elems) => {
                self.emit_array_literal(elems)?;
            }
            IrExprKind::Object(props) => {
                self.emit_object_literal(props)?;
            }
            IrExprKind::TemplateLiteral { quasis, exprs } => {
                self.emit_template_literal(quasis, exprs)?;
            }
            IrExprKind::TaggedTemplate {
                tag,
                this_expr,
                cooked,
                raw,
                exprs,
            } => {
                self.emit_tagged_template(tag, this_expr.as_deref(), cooked, raw, exprs)?;
            }

            // --- Property access ---
            IrExprKind::Member { object, property } => {
                // Wave 17 zero-alloc `arguments.length` and `arguments[i]` fast paths!
                // Eliminates `sunbeam_rt:make_arguments/1` in Express `res.set`, `app.set`,
                // `app.get`, `restore`, `wrap`, etc. while preserving 100% JS semantics.
                if matches!(object.kind, IrExprKind::Arguments) && self.direct_mode.is_none() {
                    if matches!(&property.kind, IrExprKind::String(s) if s == "length") {
                        if let Some(ya) = self.y_arguments {
                            // Lazy mode: use `erlang:length(Args)` if not yet materialized/mutated.
                            let materialized_lbl = self.new_label();
                            let done_lbl = self.new_label();
                            self.emit(Instruction::IsEqExact {
                                fail: materialized_lbl,
                                a: Operand::Y(ya),
                                b: Operand::atom("undefined"),
                            });
                            self.emit(Instruction::GcBif1 {
                                fail: 0,
                                live: 0,
                                bif: "length".into(),
                                arg: Operand::Y(self.y_args),
                                dst: Reg::X(0),
                            });
                            self.emit_jump(done_lbl);
                            self.emit_label(materialized_lbl);
                            self.emit_move(Operand::Y(ya), Reg::X(0));
                            self.emit_move(Operand::string("length"), Reg::X(1));
                            self.emit_call_ext("sunbeam_js", "get_prop", 2);
                            self.emit_label(done_lbl);
                        } else {
                            // ReadOnly mode: single BEAM BIF `erlang:length(Args)` (0 allocs!).
                            self.emit(Instruction::GcBif1 {
                                fail: 0,
                                live: 0,
                                bif: "length".into(),
                                arg: Operand::Y(self.y_args),
                                dst: Reg::X(0),
                            });
                        }
                    } else if self.y_arguments.is_none()
                        && matches!(&property.kind, IrExprKind::Int(i) if *i >= 0)
                    {
                        // ReadOnly constant index `arguments[0]`, `arguments[1]`, ...
                        if let IrExprKind::Int(i) = &property.kind {
                            self.emit_move(Operand::Y(self.y_args), Reg::X(0));
                            self.emit_move(Operand::Int(*i), Reg::X(1));
                            self.emit_call_ext("sunbeam_rt", "arg_at", 2);
                        }
                    } else {
                        // Dynamic `arguments[expr]`: evaluate property first (for side effects!),
                        // then use zero-alloc `arg_at/2` when unmaterialized & integer index.
                        self.emit_expr(property)?;
                        let slow_lbl = self.new_label();
                        let done_lbl = self.new_label();
                        if let Some(ya) = self.y_arguments {
                            self.emit(Instruction::IsEqExact {
                                fail: slow_lbl,
                                a: Operand::Y(ya),
                                b: Operand::atom("undefined"),
                            });
                        }
                        self.emit(Instruction::IsInteger {
                            fail: slow_lbl,
                            src: Operand::X(0),
                        });
                        self.emit_move(Operand::X(0), Reg::X(1));
                        self.emit_move(Operand::Y(self.y_args), Reg::X(0));
                        self.emit_call_ext("sunbeam_rt", "arg_at", 2);
                        self.emit_jump(done_lbl);
                        self.emit_label(slow_lbl);
                        let y_key = self.alloc_temp();
                        self.emit_move(Operand::X(0), Reg::Y(y_key));
                        self.emit_materialize_arguments_into_x0();
                        self.emit_move(Operand::Y(y_key), Reg::X(1));
                        self.emit_call_ext("sunbeam_js", "get_prop", 2);
                        self.free_temp(y_key);
                        self.emit_label(done_lbl);
                    }
                } else if matches!(&property.kind, IrExprKind::String(s) if s == "length") {
                    // Fast path for `expr.length`: inline `is_binary` -> `sunbeam_js:str_len/1` (AVX2 UTF-16 NIF),
                    // falling back to 1-clause `sunbeam_js:get_prop(Obj, <<"length">>)` for arrays/buffers/objects.
                    self.emit_expr(object)?;
                    let not_bin_lbl = self.new_label();
                    let done_lbl = self.new_label();
                    self.emit(Instruction::IsBinary {
                        fail: not_bin_lbl,
                        src: Operand::X(0),
                    });
                    self.emit_call_ext("sunbeam_js", "str_len", 1);
                    self.emit_jump(done_lbl);
                    self.emit_label(not_bin_lbl);
                    self.emit_move(Operand::string("length"), Reg::X(1));
                    self.emit_call_ext("sunbeam_js", "get_prop", 2);
                    self.emit_label(done_lbl);
                } else {
                    self.emit_pair_into_x0_x1(object, property)?;
                    self.emit_call_ext("sunbeam_js", "get_prop", 2);
                }
            }
            IrExprKind::PrivateMember {
                object,
                class_brand,
                field,
            } => {
                self.emit_expr(object)?;
                self.emit_move(Operand::string(class_brand), Reg::X(1));
                self.emit_move(Operand::string(field), Reg::X(2));
                self.emit_call_ext("sunbeam_js", "get_private", 3);
            }
            IrExprKind::InitPrivate {
                object,
                class_brand,
                field,
                value,
            } => {
                let y_obj = self.alloc_temp();
                self.emit_expr(object)?;
                self.emit_move(Operand::X(0), Reg::Y(y_obj));
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::X(3));
                self.emit_move(Operand::Y(y_obj), Reg::X(0));
                self.emit_move(Operand::string(class_brand), Reg::X(1));
                self.emit_move(Operand::string(field), Reg::X(2));
                self.emit_call_ext("sunbeam_js", "init_private", 4);
                self.free_temp(y_obj);
            }
            IrExprKind::SuperMember {
                super_class,
                property,
            } => {
                let y_sup = self.alloc_temp();
                self.emit_expr(super_class)?;
                self.emit_move(Operand::X(0), Reg::Y(y_sup));
                self.emit_expr(property)?;
                self.emit_move(Operand::X(0), Reg::X(2));
                self.emit_move(Operand::Y(y_sup), Reg::X(0));
                self.emit_move(Operand::Y(self.y_this), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "get_super_prop", 3);
                self.free_temp(y_sup);
            }

            // --- Calls & construction ---
            IrExprKind::Call { callee, args } => {
                if self.try_emit_direct_lexical_call(callee, args)? {
                    return Ok(());
                }
                self.emit_call_expr_with_prefix(callee, args, "call")?;
            }
            IrExprKind::MethodCall {
                object,
                property,
                args,
            } => {
                if self.try_emit_inline_math_call(object, property, args)?
                    || self.try_emit_inline_array_is_array(object, property, args)?
                {
                    return Ok(());
                }
                self.emit_method_call_expr_with_prefix(object, property, args, "call_method")?;
            }
            IrExprKind::SuperCall { super_class, args } => {
                let y_sup = self.alloc_temp();
                self.emit_expr(super_class)?;
                self.emit_move(Operand::X(0), Reg::Y(y_sup));
                self.emit_call_args_into_x0(args)?;
                self.emit_move(Operand::X(0), Reg::X(2));
                self.emit_move(Operand::Y(y_sup), Reg::X(0));
                self.emit_move(Operand::Y(self.y_this), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "construct_super", 3);
                self.free_temp(y_sup);
            }
            IrExprKind::SuperMethodCall {
                super_class,
                property,
                args,
            } => {
                let y_sup = self.alloc_temp();
                let y_prop = self.alloc_temp();
                self.emit_expr(super_class)?;
                self.emit_move(Operand::X(0), Reg::Y(y_sup));
                self.emit_expr(property)?;
                self.emit_move(Operand::X(0), Reg::Y(y_prop));
                self.emit_call_args_into_x0(args)?;
                self.emit_move(Operand::X(0), Reg::X(3));
                self.emit_move(Operand::Y(y_sup), Reg::X(0));
                self.emit_move(Operand::Y(self.y_this), Reg::X(1));
                self.emit_move(Operand::Y(y_prop), Reg::X(2));
                self.emit_call_ext("sunbeam_rt", "call_super_method", 4);
                self.free_temp(y_prop);
                self.free_temp(y_sup);
            }
            IrExprKind::New { callee, args } => {
                let y_ctor = self.alloc_temp();
                self.emit_expr(callee)?;
                self.emit_move(Operand::X(0), Reg::Y(y_ctor));
                self.emit_call_args_into_x0(args)?;
                self.emit_move(Operand::X(0), Reg::X(1));
                self.emit_move(Operand::Y(y_ctor), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "construct", 2);
                self.free_temp(y_ctor);
            }

            // --- Optional chaining ---
            IrExprKind::OptionalChain { base, chain } => {
                self.emit_optional_chain(base, chain, false)?;
            }

            // --- Operators ---
            IrExprKind::Unary { op, operand } => {
                self.emit_expr(operand)?;
                match op {
                    UnaryOp::Neg => {
                        let slow_lbl = self.new_label();
                        let done_lbl = self.new_label();
                        self.emit(Instruction::IsInteger {
                            fail: slow_lbl,
                            src: Operand::X(0),
                        });
                        // Guard x != 0 so `-0` produces `-0.0` via `sunbeam_js:neg/1`
                        self.emit(Instruction::IsNeExact {
                            fail: slow_lbl,
                            a: Operand::X(0),
                            b: Operand::Int(0),
                        });
                        self.emit(Instruction::GcBif1 {
                            fail: 0,
                            live: 1,
                            bif: "-".to_string(),
                            arg: Operand::X(0),
                            dst: Reg::X(0),
                        });
                        self.emit_jump(done_lbl);
                        self.emit_label(slow_lbl);
                        self.emit_call_ext("sunbeam_js", "neg", 1);
                        self.emit_label(done_lbl);
                    }
                    UnaryOp::Pos => {
                        let slow_lbl = self.new_label();
                        let done_lbl = self.new_label();
                        self.emit(Instruction::IsInteger {
                            fail: slow_lbl,
                            src: Operand::X(0),
                        });
                        self.emit_jump(done_lbl);
                        self.emit_label(slow_lbl);
                        self.emit_call_ext("sunbeam_js", "pos", 1);
                        self.emit_label(done_lbl);
                    }
                    UnaryOp::LogNot => {
                        let ret_true_lbl = self.new_label();
                        let ret_false_lbl = self.new_label();
                        let done_lbl = self.new_label();
                        self.emit(Instruction::IsNeExact {
                            fail: ret_false_lbl,
                            a: Operand::X(0),
                            b: Operand::atom("true"),
                        });
                        self.emit(Instruction::IsNeExact {
                            fail: ret_true_lbl,
                            a: Operand::X(0),
                            b: Operand::atom("false"),
                        });
                        self.emit(Instruction::IsNeExact {
                            fail: ret_true_lbl,
                            a: Operand::X(0),
                            b: Operand::atom("undefined"),
                        });
                        self.emit(Instruction::IsNeExact {
                            fail: ret_true_lbl,
                            a: Operand::X(0),
                            b: Operand::atom("null"),
                        });
                        self.emit(Instruction::IsNeExact {
                            fail: ret_true_lbl,
                            a: Operand::X(0),
                            b: Operand::Int(0),
                        });
                        self.emit_call_ext("sunbeam_js", "log_not", 1);
                        self.emit_jump(done_lbl);
                        self.emit_label(ret_true_lbl);
                        self.emit_move(Operand::atom("true"), Reg::X(0));
                        self.emit_jump(done_lbl);
                        self.emit_label(ret_false_lbl);
                        self.emit_move(Operand::atom("false"), Reg::X(0));
                        self.emit_label(done_lbl);
                    }
                    UnaryOp::BitNot => {
                        let slow_lbl = self.new_label();
                        let done_lbl = self.new_label();
                        self.emit(Instruction::IsInteger {
                            fail: slow_lbl,
                            src: Operand::X(0),
                        });
                        self.emit(Instruction::GcBif1 {
                            fail: 0,
                            live: 1,
                            bif: "bnot".to_string(),
                            arg: Operand::X(0),
                            dst: Reg::X(0),
                        });
                        self.emit(Instruction::GcBif2 {
                            fail: 0,
                            live: 1,
                            bif: "band".to_string(),
                            arg1: Operand::X(0),
                            arg2: Operand::Int(0xFFFF_FFFF),
                            dst: Reg::X(0),
                        });
                        self.emit_sign_extend_u32_x0();
                        self.emit_jump(done_lbl);
                        self.emit_label(slow_lbl);
                        self.emit_call_ext("sunbeam_js", "bit_not", 1);
                        self.emit_label(done_lbl);
                    }
                    UnaryOp::Typeof => {
                        let not_num = self.new_label();
                        let not_bin = self.new_label();
                        let not_undef = self.new_label();
                        let not_bool = self.new_label();
                        let not_null = self.new_label();
                        let not_fn = self.new_label();
                        let not_obj = self.new_label();
                        let slow = self.new_label();
                        let done = self.new_label();

                        self.emit(Instruction::IsNumber {
                            fail: not_num,
                            src: Operand::X(0),
                        });
                        self.emit_move(Operand::string("number"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_num);
                        self.emit(Instruction::IsBinary {
                            fail: not_bin,
                            src: Operand::X(0),
                        });
                        self.emit_move(Operand::string("string"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_bin);
                        self.emit(Instruction::IsEqExact {
                            fail: not_undef,
                            a: Operand::X(0),
                            b: Operand::atom("undefined"),
                        });
                        self.emit_move(Operand::string("undefined"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_undef);
                        self.emit(Instruction::IsBoolean {
                            fail: not_bool,
                            src: Operand::X(0),
                        });
                        self.emit_move(Operand::string("boolean"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_bool);
                        self.emit(Instruction::IsEqExact {
                            fail: not_null,
                            a: Operand::X(0),
                            b: Operand::atom("null"),
                        });
                        self.emit_move(Operand::string("object"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_null);
                        self.emit(Instruction::IsTaggedTuple {
                            fail: not_fn,
                            src: Operand::X(0),
                            arity: 2,
                            tag: "ts_fn".to_string(),
                        });
                        self.emit_move(Operand::string("function"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_fn);
                        self.emit(Instruction::IsTaggedTuple {
                            fail: not_obj,
                            src: Operand::X(0),
                            arity: 2,
                            tag: "ts_obj".to_string(),
                        });
                        self.emit_move(Operand::string("object"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(not_obj);
                        self.emit(Instruction::IsTaggedTuple {
                            fail: slow,
                            src: Operand::X(0),
                            arity: 2,
                            tag: "ts_arr".to_string(),
                        });
                        self.emit_move(Operand::string("object"), Reg::X(0));
                        self.emit_jump(done);

                        self.emit_label(slow);
                        self.emit_call_ext("sunbeam_js", "typeof", 1);
                        self.emit_label(done);
                    }
                    UnaryOp::Void => self.emit_move(Operand::atom("undefined"), Reg::X(0)),
                }
            }
            IrExprKind::Delete { object, property } => {
                self.emit_pair_into_x0_x1(object, property)?;
                self.emit_call_ext("sunbeam_js", "del_prop", 2);
            }
            IrExprKind::Binary { op, left, right } => {
                self.emit_binary_expr(*op, left, right)?;
            }
            IrExprKind::Logical { op, left, right } => {
                self.emit_logical(*op, left, right)?;
            }
            IrExprKind::Conditional {
                cond,
                consequent,
                alternate,
            } => {
                let alt_lbl = self.new_label();
                let end_lbl = self.new_label();
                let y_res = self.alloc_temp();

                self.emit_branch_if_falsy(cond, alt_lbl)?;
                self.emit_expr(consequent)?;
                self.emit_move(Operand::X(0), Reg::Y(y_res));
                if !self.terminated {
                    self.emit_jump(end_lbl);
                }

                self.emit_label(alt_lbl);
                self.emit_expr(alternate)?;
                self.emit_move(Operand::X(0), Reg::Y(y_res));
                if !self.terminated {
                    self.emit_jump(end_lbl);
                }

                self.emit_label(end_lbl);
                self.emit_move(Operand::Y(y_res), Reg::X(0));
                self.free_temp(y_res);
            }
            IrExprKind::Assign { target, value } => {
                self.emit_assign(target, value)?;
            }
            IrExprKind::CompoundAssign { op, target, value } => {
                self.emit_compound_assign(*op, target, value)?;
            }
            IrExprKind::LogicalAssign { op, target, value } => {
                self.emit_logical_assign(*op, target, value)?;
            }
            IrExprKind::Update { op, prefix, target } => {
                self.emit_update(*op, *prefix, target)?;
            }
            IrExprKind::Sequence(exprs) => {
                if exprs.is_empty() {
                    self.emit_move(Operand::atom("undefined"), Reg::X(0));
                } else {
                    for e in exprs {
                        self.emit_expr(e)?;
                    }
                }
            }

            // --- Async & generators ---
            IrExprKind::Await(inner) => match &inner.kind {
                IrExprKind::Call { callee, args } => {
                    self.emit_call_expr_with_prefix(callee, args, "call_await")?;
                }
                IrExprKind::MethodCall {
                    object,
                    property,
                    args,
                } => {
                    self.emit_method_call_expr_with_prefix(
                        object,
                        property,
                        args,
                        "call_method_await",
                    )?;
                }
                IrExprKind::OptionalChain { base, chain }
                    if matches!(chain.last(), Some(IrOptionalOp::Call { .. })) =>
                {
                    self.emit_optional_chain(base, chain, true)?;
                }
                _ => {
                    self.emit_expr(inner)?;
                    self.emit_call_ext("sunbeam_rt", "await", 1);
                }
            },
            IrExprKind::Yield { value, delegate } => {
                if let Some(v) = value {
                    self.emit_expr(v)?;
                } else {
                    self.emit_move(Operand::atom("undefined"), Reg::X(0));
                }
                if *delegate {
                    self.emit_call_ext("sunbeam_rt", "gen_yield_star", 1);
                } else {
                    self.emit_call_ext("sunbeam_rt", "gen_yield", 1);
                }
            }

            // --- Destructuring rest helpers ---
            IrExprKind::ObjectRest {
                source,
                excluded_keys,
            } => {
                let y_src = self.alloc_temp();
                self.emit_expr(source)?;
                self.emit_move(Operand::X(0), Reg::Y(y_src));

                let mut key_ys = Vec::with_capacity(excluded_keys.len());
                for k in excluded_keys {
                    let yk = self.alloc_temp();
                    self.emit_expr(k)?;
                    self.emit_move(Operand::X(0), Reg::Y(yk));
                    key_ys.push(yk);
                }
                self.emit_list_from_y_slots(&key_ys);
                self.emit_move(Operand::X(0), Reg::X(1));
                self.emit_move(Operand::Y(y_src), Reg::X(0));
                self.emit_call_ext("sunbeam_js", "object_rest", 2);

                for yk in key_ys.into_iter().rev() {
                    self.free_temp(yk);
                }
                self.free_temp(y_src);
            }
            IrExprKind::ArrayRest {
                iterable,
                start_index,
            } => {
                self.emit_expr(iterable)?;
                self.emit_move(Operand::Int(*start_index as i64), Reg::X(1));
                self.emit_call_ext("sunbeam_js", "array_rest", 2);
            }

            // --- Inline statement block producing a value ---
            IrExprKind::BlockExpr { stmts, result } => {
                self.emit_stmts(stmts)?;
                self.emit_expr(result)?;
            }
        }

        Ok(())
    }

    pub(crate) fn emit_import_source(&mut self, source: &ImportSource) {
        match source {
            ImportSource::Relative { module_atom, .. } => {
                self.emit_move(Operand::atom(module_atom), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "import_mod", 1);
            }
            ImportSource::NodeBuiltin { specifier } => {
                self.emit_move(Operand::string(specifier), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "import_node", 1);
            }
            ImportSource::SunbeamBuiltin(specifier) => {
                self.emit_move(Operand::string(specifier), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "import_sunbeam", 1);
            }
            ImportSource::OtpModule { module_atom } => {
                self.emit_move(Operand::atom(module_atom), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "import_otp", 1);
            }
            ImportSource::ErlExtern { module_atom, .. } => {
                self.emit_move(Operand::atom(module_atom), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "import_extern", 1);
            }
        }
    }

    /// Load the function's `arguments` object into `x0`, lazily allocating and caching it
    /// in `y_arguments` on first escaping access (0 allocations on read-only fast paths!).
    fn emit_materialize_arguments_into_x0(&mut self) {
        if let Some(ya) = self.y_arguments {
            let already_init_lbl = self.new_label();
            let done_lbl = self.new_label();
            self.emit(Instruction::IsEqExact {
                fail: already_init_lbl,
                a: Operand::Y(ya),
                b: Operand::atom("undefined"),
            });
            self.emit_move(Operand::Y(self.y_args), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "make_arguments", 1);
            self.emit_move(Operand::X(0), Reg::Y(ya));
            self.emit_jump(done_lbl);
            self.emit_label(already_init_lbl);
            self.emit_move(Operand::Y(ya), Reg::X(0));
            self.emit_label(done_lbl);
        } else {
            self.emit_move(Operand::Y(self.y_args), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "make_arguments", 1);
        }
    }

    fn emit_make_closure(
        &mut self,
        func_id: FuncId,
        captures: &[CaptureSource],
    ) -> Result<(), CodegenError> {
        let target_fn = self
            .module
            .functions
            .get(func_id.0 as usize)
            .ok_or(CodegenError::InvalidFuncId(func_id))?;

        let js_name = target_fn.js_name.clone();
        let arity = target_fn.arity as i64;
        let kind_atom = if target_fn.kind == sunbeam_ir::FunctionKind::Async
            && self.direct_analysis.async_sync_funcs.contains(&func_id)
        {
            "async_sync"
        } else {
            target_fn.kind.abi_atom()
        };

        // Fast direct-arity closure path (`sunbeam_rt:make_fn_direct/5`):
        // Targets `'__fn_<id>$direct'` directly via `make_fun3` (with `env: []` when 0 captures,
        // or `env: [EnvTuple]` when capturing) so `call0..3` / `call_method0..3` invoke the
        // native BEAM fun with ZERO `ArgsList` cons-cell allocation!
        if let Some(dinfo) = self.direct_analysis.direct_funcs.get(&func_id) {
            let entry_label = dinfo.decl.entry_label;
            let has_env = dinfo.has_env;
            let tag_atom = dinfo.tag_atom();

            if has_env {
                let mut ops = Vec::with_capacity(captures.len());
                for cap in captures {
                    match cap {
                        CaptureSource::ParentLocal(lid) => {
                            ops.push(Operand::Y(self.local_y(*lid)?));
                        }
                        CaptureSource::ParentCapture(cid) => {
                            ops.push(Operand::Y(self.capture_y(*cid)?));
                        }
                        CaptureSource::ParentThis => {
                            ops.push(Operand::Y(self.y_this));
                        }
                    }
                }
                self.emit_test_heap(captures.len() as u32 + 1, 0);
                self.emit(Instruction::PutTuple2 {
                    dst: Reg::X(0),
                    elements: ops,
                });
                self.emit_test_heap_alloc(
                    vec![
                        AllocItem::Words(1),
                        AllocItem::Floats(0),
                        AllocItem::Funs(1),
                    ],
                    1,
                );
                self.emit(Instruction::MakeFun3 {
                    entry_label,
                    dst: Reg::X(0),
                    env: vec![Operand::X(0)],
                });
            } else {
                self.emit_test_heap_alloc(
                    vec![
                        AllocItem::Words(1),
                        AllocItem::Floats(0),
                        AllocItem::Funs(1),
                    ],
                    0,
                );
                self.emit(Instruction::MakeFun3 {
                    entry_label,
                    dst: Reg::X(0),
                    env: vec![],
                });
            }

            // Wave 17: Pure in-memory zero-ref closure `{ts_fast_fn, Tag, DirectFun, Name, Arity}`!
            // Zero `alloc_ref`, zero `erlang:put`, zero `erlang:get`, zero ETS.
            if self.func.kind != sunbeam_ir::FunctionKind::ModuleInit
                && self.direct_analysis.fast_fn_funcs.contains(&func_id)
            {
                self.emit_test_heap(6, 1);
                self.emit(Instruction::PutTuple2 {
                    dst: Reg::X(0),
                    elements: vec![
                        Operand::atom("ts_fast_fn"),
                        Operand::atom(tag_atom),
                        Operand::X(0),
                        Operand::string(js_name),
                        Operand::Int(arity),
                    ],
                });
                return Ok(());
            }

            self.emit_move(Operand::atom(tag_atom), Reg::X(1));
            self.emit_move(Operand::string(js_name), Reg::X(2));
            self.emit_move(Operand::Int(arity), Reg::X(3));
            self.emit_move(Operand::atom(kind_atom), Reg::X(4));
            self.emit_call_ext("sunbeam_rt", "make_fn_direct", 5);
            return Ok(());
        }

        let target_decl = self
            .func_decls
            .get(&func_id)
            .ok_or(CodegenError::InvalidFuncId(func_id))?;
        let entry_label = target_decl.entry_label;

        // Build EnvTuple in x0
        if captures.is_empty() {
            self.emit_move(Operand::Literal(EtfTerm::Tuple(Vec::new())), Reg::X(0));
        } else {
            let mut ops = Vec::with_capacity(captures.len());
            for cap in captures {
                match cap {
                    CaptureSource::ParentLocal(lid) => {
                        ops.push(Operand::Y(self.local_y(*lid)?));
                    }
                    CaptureSource::ParentCapture(cid) => {
                        ops.push(Operand::Y(self.capture_y(*cid)?));
                    }
                    CaptureSource::ParentThis => {
                        ops.push(Operand::Y(self.y_this));
                    }
                }
            }
            self.emit_test_heap(captures.len() as u32 + 1, 0);
            self.emit(Instruction::PutTuple2 {
                dst: Reg::X(0),
                elements: ops,
            });
        }

        // Create native 2-arity BEAM closure via `make_fun3` capturing EnvTuple (`num_free = 1`)
        self.emit_test_heap_alloc(
            vec![
                AllocItem::Words(1),
                AllocItem::Floats(0),
                AllocItem::Funs(1),
            ],
            1,
        );
        self.emit(Instruction::MakeFun3 {
            entry_label,
            dst: Reg::X(0),
            env: vec![Operand::X(0)],
        });

        // Wrap into JS function `{ts_fn, Ref}` via `sunbeam_rt:make_fn/4`
        self.emit_move(Operand::string(js_name), Reg::X(1));
        self.emit_move(Operand::Int(arity), Reg::X(2));
        self.emit_move(Operand::atom(kind_atom), Reg::X(3));
        self.emit_call_ext("sunbeam_rt", "make_fn", 4);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn emit_class(
        &mut self,
        name: &str,
        super_class: Option<&IrExpr>,
        ctor: FuncId,
        ctor_captures: &[CaptureSource],
        members: &[IrClassMember],
        static_init: Option<FuncId>,
        static_init_captures: &[CaptureSource],
    ) -> Result<(), CodegenError> {
        let y_super = self.alloc_temp();
        let y_ctor = self.alloc_temp();
        let y_cls = self.alloc_temp();

        if let Some(sc) = super_class {
            self.emit_expr(sc)?;
            self.emit_move(Operand::X(0), Reg::Y(y_super));
        } else {
            self.emit_move(Operand::atom("undefined"), Reg::Y(y_super));
        }

        self.emit_make_closure(ctor, ctor_captures)?;
        self.emit_move(Operand::X(0), Reg::Y(y_ctor));

        self.emit_move(Operand::string(name), Reg::X(0));
        self.emit_move(Operand::Y(y_ctor), Reg::X(1));
        self.emit_move(Operand::Y(y_super), Reg::X(2));
        self.emit_call_ext("sunbeam_js", "create_class", 3);
        self.emit_move(Operand::X(0), Reg::Y(y_cls));

        for member in members {
            let y_key = self.alloc_temp();
            let y_fn = self.alloc_temp();
            self.emit_expr(&member.key)?;
            self.emit_move(Operand::X(0), Reg::Y(y_key));
            self.emit_expr(&member.func)?;
            self.emit_move(Operand::X(0), Reg::Y(y_fn));

            let is_static_atom = Operand::atom(if member.is_static { "true" } else { "false" });
            match member.kind {
                ClassMemberKind::Method => {
                    self.emit_move(Operand::Y(y_cls), Reg::X(0));
                    self.emit_move(Operand::Y(y_key), Reg::X(1));
                    self.emit_move(Operand::Y(y_fn), Reg::X(2));
                    self.emit_move(is_static_atom, Reg::X(3));
                    self.emit_call_ext("sunbeam_js", "define_method", 4);
                }
                ClassMemberKind::Getter | ClassMemberKind::Setter => {
                    let kind_atom = match member.kind {
                        ClassMemberKind::Getter => "get",
                        ClassMemberKind::Setter => "set",
                        ClassMemberKind::Method => unreachable!(),
                    };
                    self.emit_move(Operand::Y(y_cls), Reg::X(0));
                    self.emit_move(Operand::Y(y_key), Reg::X(1));
                    self.emit_move(Operand::atom(kind_atom), Reg::X(2));
                    self.emit_move(Operand::Y(y_fn), Reg::X(3));
                    self.emit_move(is_static_atom, Reg::X(4));
                    self.emit_call_ext("sunbeam_js", "define_accessor", 5);
                }
            }
            self.free_temp(y_fn);
            self.free_temp(y_key);
        }

        if let Some(sinit) = static_init {
            self.emit_make_closure(sinit, static_init_captures)?;
            self.emit_move(Operand::Y(y_cls), Reg::X(1));
            self.emit_call_ext("sunbeam_rt", "call0", 2);
        }

        self.emit_move(Operand::Y(y_cls), Reg::X(0));
        self.free_temp(y_cls);
        self.free_temp(y_ctor);
        self.free_temp(y_super);
        Ok(())
    }

    fn emit_array_literal(&mut self, elems: &[IrArrayElem]) -> Result<(), CodegenError> {
        if elems.is_empty() {
            self.emit_call_ext("sunbeam_js", "new_array", 0);
            return Ok(());
        }

        let has_special = elems
            .iter()
            .any(|e| !matches!(e, IrArrayElem::Expr(_)));

        if !has_special {
            // Fast path 1: all elements are compile-time constants -> zero-alloc LitT list!
            let const_terms: Option<Vec<EtfTerm>> = elems
                .iter()
                .map(|elem| match elem {
                    IrArrayElem::Expr(e) => Self::try_const_etf(e),
                    _ => None,
                })
                .collect();
            if let Some(terms) = const_terms {
                self.emit_move(Operand::Literal(EtfTerm::List(terms)), Reg::X(0));
                self.emit_call_ext("sunbeam_js", "new_array", 1);
                return Ok(());
            }

            // Fast path 2: all elements are simple operands -> zero temp Y spills!
            let simple_ops: Option<Vec<Operand>> = elems
                .iter()
                .map(|elem| match elem {
                    IrArrayElem::Expr(e) => self.try_simple_operand(e),
                    _ => None,
                })
                .collect();
            if let Some(ops) = simple_ops {
                self.emit_list_from_operands_into(&ops, Reg::X(0));
                self.emit_call_ext("sunbeam_js", "new_array", 1);
                return Ok(());
            }

            if elems.len() <= 64 {
                let mut ys = Vec::with_capacity(elems.len());
                for elem in elems {
                    if let IrArrayElem::Expr(e) = elem {
                        let y = self.alloc_temp();
                        self.emit_expr(e)?;
                        self.emit_move(Operand::X(0), Reg::Y(y));
                        ys.push(y);
                    }
                }
                self.emit_list_from_y_slots(&ys);
                self.emit_call_ext("sunbeam_js", "new_array", 1);
                for y in ys.into_iter().rev() {
                    self.free_temp(y);
                }
                return Ok(());
            }
        }
        {
            let y_arr = self.alloc_temp();
            self.emit_call_ext("sunbeam_js", "new_array", 0);
            self.emit_move(Operand::X(0), Reg::Y(y_arr));

            for elem in elems {
                match elem {
                    IrArrayElem::Expr(e) => {
                        self.emit_expr(e)?;
                        self.emit_move(Operand::X(0), Reg::X(1));
                        self.emit_move(Operand::Y(y_arr), Reg::X(0));
                        self.emit_call_ext("sunbeam_js", "array_push", 2);
                    }
                    IrArrayElem::Spread(e) => {
                        self.emit_expr(e)?;
                        self.emit_move(Operand::X(0), Reg::X(1));
                        self.emit_move(Operand::Y(y_arr), Reg::X(0));
                        self.emit_call_ext("sunbeam_js", "array_push_spread", 2);
                    }
                    IrArrayElem::Hole => {
                        self.emit_move(Operand::Y(y_arr), Reg::X(0));
                        self.emit_call_ext("sunbeam_js", "array_push_hole", 1);
                    }
                }
            }

            self.emit_move(Operand::Y(y_arr), Reg::X(0));
            self.free_temp(y_arr);
        }
        Ok(())
    }

    fn emit_object_literal(&mut self, props: &[IrObjProp]) -> Result<(), CodegenError> {
        if props.is_empty() {
            self.emit_call_ext("sunbeam_js", "new_object", 0);
            return Ok(());
        }

        // Fast path: all properties are plain `KeyValue` -> single `sunbeam_js:new_object(Pairs)` call!
        let all_kv = props
            .iter()
            .all(|p| matches!(p, IrObjProp::KeyValue { .. }));
        if all_kv {
            // Fast path 1: all keys & values are compile-time constants -> zero-alloc LitT pairs!
            let const_pairs: Option<Vec<EtfTerm>> = props
                .iter()
                .map(|p| match p {
                    IrObjProp::KeyValue { key, value } => {
                        let k = Self::try_const_etf(key)?;
                        let v = Self::try_const_etf(value)?;
                        Some(EtfTerm::Tuple(vec![k, v]))
                    }
                    _ => None,
                })
                .collect();
            if let Some(pairs) = const_pairs {
                self.emit_move(Operand::Literal(EtfTerm::List(pairs)), Reg::X(0));
                self.emit_call_ext("sunbeam_js", "new_object", 1);
                return Ok(());
            }

            // Fast path 2: all keys & values are simple (side-effect-free) operands -> zero temp Y spills!
            let all_simple: Option<Vec<(Operand, Operand)>> = props
                .iter()
                .map(|p| match p {
                    IrObjProp::KeyValue { key, value } => {
                        Some((self.try_simple_operand(key)?, self.try_simple_operand(value)?))
                    }
                    _ => None,
                })
                .collect();

            if all_simple.is_some() || props.len() <= 64 {
                let (pair_ops, allocated_temps) = if let Some(ops) = all_simple {
                    (ops, Vec::new())
                } else {
                    // Evaluate every key & value strictly left-to-right (spilling any non-constant
                    // operand into a temp Y slot so later side effects cannot alter earlier values).
                    let mut temps = Vec::new();
                    let mut ops = Vec::with_capacity(props.len());
                    for prop in props {
                        if let IrObjProp::KeyValue { key, value } = prop {
                            let k_op = if let Some(c) = Self::try_const_etf(key) {
                                Operand::Literal(c)
                            } else {
                                let yk = self.alloc_temp();
                                self.emit_expr(key)?;
                                self.emit_move(Operand::X(0), Reg::Y(yk));
                                temps.push(yk);
                                Operand::Y(yk)
                            };
                            let v_op = if let Some(c) = Self::try_const_etf(value) {
                                Operand::Literal(c)
                            } else {
                                let yv = self.alloc_temp();
                                self.emit_expr(value)?;
                                self.emit_move(Operand::X(0), Reg::Y(yv));
                                temps.push(yv);
                                Operand::Y(yv)
                            };
                            ops.push((k_op, v_op));
                        }
                    }
                    (ops, temps)
                };

                // 3 words per 2-tuple + 2 words per cons cell = 5 words per pair
                self.emit_test_heap((pair_ops.len() as u32) * 5, 0);
                self.emit_move(Operand::Nil, Reg::X(0));
                for (k_op, v_op) in pair_ops.into_iter().rev() {
                    self.emit(Instruction::PutTuple2 {
                        dst: Reg::X(1),
                        elements: vec![k_op, v_op],
                    });
                    self.emit(Instruction::PutList {
                        head: Operand::X(1),
                        tail: Operand::X(0),
                        dst: Reg::X(0),
                    });
                }
                self.emit_call_ext("sunbeam_js", "new_object", 1);

                for y in allocated_temps.into_iter().rev() {
                    self.free_temp(y);
                }
                return Ok(());
            }
        }

        let y_obj = self.alloc_temp();
        self.emit_call_ext("sunbeam_js", "new_object", 0);
        self.emit_move(Operand::X(0), Reg::Y(y_obj));

        for prop in props {
            match prop {
                IrObjProp::KeyValue { key, value } => {
                    let y_k = self.alloc_temp();
                    self.emit_expr(key)?;
                    self.emit_move(Operand::X(0), Reg::Y(y_k));
                    self.emit_expr(value)?;
                    self.emit_move(Operand::X(0), Reg::X(2));
                    self.emit_move(Operand::Y(y_obj), Reg::X(0));
                    self.emit_move(Operand::Y(y_k), Reg::X(1));
                    self.emit_call_ext("sunbeam_js", "set_prop", 3);
                    self.free_temp(y_k);
                }
                IrObjProp::Getter { key, func } => {
                    let y_k = self.alloc_temp();
                    self.emit_expr(key)?;
                    self.emit_move(Operand::X(0), Reg::Y(y_k));
                    self.emit_expr(func)?;
                    self.emit_move(Operand::X(0), Reg::X(2));
                    self.emit_move(Operand::Y(y_obj), Reg::X(0));
                    self.emit_move(Operand::Y(y_k), Reg::X(1));
                    self.emit_call_ext("sunbeam_js", "define_getter", 3);
                    self.free_temp(y_k);
                }
                IrObjProp::Setter { key, func } => {
                    let y_k = self.alloc_temp();
                    self.emit_expr(key)?;
                    self.emit_move(Operand::X(0), Reg::Y(y_k));
                    self.emit_expr(func)?;
                    self.emit_move(Operand::X(0), Reg::X(2));
                    self.emit_move(Operand::Y(y_obj), Reg::X(0));
                    self.emit_move(Operand::Y(y_k), Reg::X(1));
                    self.emit_call_ext("sunbeam_js", "define_setter", 3);
                    self.free_temp(y_k);
                }
                IrObjProp::Spread(src) => {
                    self.emit_expr(src)?;
                    self.emit_move(Operand::X(0), Reg::X(1));
                    self.emit_move(Operand::Y(y_obj), Reg::X(0));
                    self.emit_call_ext("sunbeam_js", "object_assign_spread", 2);
                }
            }
        }

        self.emit_move(Operand::Y(y_obj), Reg::X(0));
        self.free_temp(y_obj);
        Ok(())
    }

    fn emit_template_literal(
        &mut self,
        quasis: &[String],
        exprs: &[IrExpr],
    ) -> Result<(), CodegenError> {
        if exprs.is_empty() {
            let s = quasis.first().map(String::as_str).unwrap_or("");
            self.emit_move(Operand::string(s), Reg::X(0));
            return Ok(());
        }

        let mut expr_ys = Vec::with_capacity(exprs.len());
        for e in exprs {
            let y = self.alloc_temp();
            self.emit_expr(e)?;
            self.emit_move(Operand::X(0), Reg::Y(y));
            expr_ys.push(y);
        }

        // Interleave quasis and evaluated expressions into a single Erlang list
        let mut parts: Vec<Operand> = Vec::with_capacity(quasis.len() + expr_ys.len());
        for i in 0..quasis.len().max(expr_ys.len()) {
            if let Some(q) = quasis.get(i) {
                if !q.is_empty() {
                    parts.push(Operand::string(q));
                }
            }
            if let Some(&y) = expr_ys.get(i) {
                parts.push(Operand::Y(y));
            }
        }

        if parts.is_empty() {
            self.emit_move(Operand::string(""), Reg::X(0));
        } else {
            self.emit_test_heap((parts.len() as u32) * 2, 0);
            self.emit_move(Operand::Nil, Reg::X(0));
            for op in parts.into_iter().rev() {
                self.emit(Instruction::PutList {
                    head: op,
                    tail: Operand::X(0),
                    dst: Reg::X(0),
                });
            }
            self.emit_call_ext("sunbeam_js", "concat_template", 1);
        }

        for y in expr_ys.into_iter().rev() {
            self.free_temp(y);
        }
        Ok(())
    }

    fn emit_tagged_template(
        &mut self,
        tag: &IrExpr,
        this_expr: Option<&IrExpr>,
        cooked: &[Option<String>],
        raw: &[String],
        exprs: &[IrExpr],
    ) -> Result<(), CodegenError> {
        let y_tag = self.alloc_temp();
        let y_this = self.alloc_temp();

        if let Some(te) = this_expr {
            self.emit_expr(te)?;
            self.emit_move(Operand::X(0), Reg::Y(y_this));
        } else {
            self.emit_move(Operand::atom("undefined"), Reg::Y(y_this));
        }
        self.emit_expr(tag)?;
        self.emit_move(Operand::X(0), Reg::Y(y_tag));

        let mut expr_ys = Vec::with_capacity(exprs.len());
        for e in exprs {
            let y = self.alloc_temp();
            self.emit_expr(e)?;
            self.emit_move(Operand::X(0), Reg::Y(y));
            expr_ys.push(y);
        }

        self.emit_list_from_y_slots(&expr_ys);
        self.emit_move(Operand::X(0), Reg::X(4));

        let cooked_etf = EtfTerm::List(
            cooked
                .iter()
                .map(|c| match c {
                    Some(s) => EtfTerm::utf8_binary(s),
                    None => EtfTerm::Atom("undefined".into()),
                })
                .collect(),
        );
        let raw_etf = EtfTerm::List(raw.iter().map(EtfTerm::utf8_binary).collect());

        self.emit_move(Operand::Y(y_tag), Reg::X(0));
        self.emit_move(Operand::Y(y_this), Reg::X(1));
        self.emit_move(Operand::Literal(cooked_etf), Reg::X(2));
        self.emit_move(Operand::Literal(raw_etf), Reg::X(3));
        self.emit_call_ext("sunbeam_js", "tagged_template", 5);

        for y in expr_ys.into_iter().rev() {
            self.free_temp(y);
        }
        self.free_temp(y_this);
        self.free_temp(y_tag);
        Ok(())
    }

    /// If every argument is a non-spread compile-time constant, return a zero-alloc `LitT` list operand.
    fn try_const_call_args(args: &[IrCallArg]) -> Option<Operand> {
        if args.is_empty() {
            return Some(Operand::Nil);
        }
        let mut terms = Vec::with_capacity(args.len());
        for arg in args {
            match arg {
                IrCallArg::Expr(e) => terms.push(Self::try_const_etf(e)?),
                IrCallArg::Spread(_) => return None,
            }
        }
        Some(Operand::Literal(EtfTerm::List(terms)))
    }

    /// If every argument is a non-spread simple operand, return them without temp Y spills.
    fn try_simple_call_args(&self, args: &[IrCallArg]) -> Option<Vec<Operand>> {
        let mut ops = Vec::with_capacity(args.len());
        for arg in args {
            match arg {
                IrCallArg::Expr(e) => ops.push(self.try_simple_operand(e)?),
                IrCallArg::Spread(_) => return None,
            }
        }
        Some(ops)
    }

    /// Build an Erlang list from already-available `Operand`s (literals / Y regs) into `dst`.
    fn emit_list_from_operands_into(&mut self, ops: &[Operand], dst: Reg) {
        if self.terminated {
            return;
        }
        if ops.is_empty() {
            self.emit_move(Operand::Nil, dst);
            return;
        }
        self.emit_test_heap((ops.len() as u32) * 2, 0);
        self.emit_move(Operand::Nil, dst);
        let dst_op = Operand::from(dst);
        for op in ops.iter().rev() {
            self.emit(Instruction::PutList {
                head: op.clone(),
                tail: dst_op.clone(),
                dst,
            });
        }
    }

    /// Attempt to emit a direct local BEAM `call` to `'__fn_<id>$direct'/N` when `callee` is a
    /// provably immutable lexical binding (`Local` or `Capture`) to a qualifying function in the
    /// same module. Returns `Ok(true)` if emitted, `Ok(false)` to fall back to `sunbeam_rt:call*`.
    fn try_emit_direct_lexical_call(
        &mut self,
        callee: &IrExpr,
        args: &[IrCallArg],
    ) -> Result<bool, CodegenError> {
        // Spread arguments require dynamic list expansion -> fall back to `sunbeam_rt:call/3`.
        let mut arg_exprs = Vec::with_capacity(args.len());
        for a in args {
            match a {
                IrCallArg::Expr(e) => arg_exprs.push(e),
                IrCallArg::Spread(_) => return Ok(false),
            }
        }

        enum DirectEnv {
            None,
            SelfEnv(u32),
            Build(Vec<CaptureSource>),
        }

        let (direct_label, num_params, direct_arity, env_plan, guard_y) = match &callee.kind {
            IrExprKind::Local(lid) => {
                let Some(binding) = self
                    .direct_analysis
                    .immutable_locals
                    .get(&(self.func.id, *lid))
                else {
                    return Ok(false);
                };
                let Some(dinfo) = self.direct_analysis.direct_funcs.get(&binding.func_id) else {
                    return Ok(false);
                };
                if self
                    .module
                    .functions
                    .get(binding.func_id.0 as usize)
                    .is_some_and(|f| f.kind == sunbeam_ir::FunctionKind::Async)
                {
                    return Ok(false);
                }
                if dinfo.uses_this {
                    return Ok(false);
                }
                let y_callee = self.local_y(*lid)?;
                let env_plan = if !dinfo.has_env {
                    DirectEnv::None
                } else {
                    DirectEnv::Build(binding.captures.clone())
                };
                (
                    dinfo.decl.entry_label,
                    dinfo.num_params,
                    dinfo.direct_arity,
                    env_plan,
                    Some(y_callee),
                )
            }
            IrExprKind::Capture(cid) => {
                let Some(binding) = self.direct_analysis.resolve_capture_binding(
                    self.module,
                    self.func,
                    cid.0,
                ) else {
                    return Ok(false);
                };
                let Some(dinfo) = self.direct_analysis.direct_funcs.get(&binding.func_id) else {
                    return Ok(false);
                };
                if self
                    .module
                    .functions
                    .get(binding.func_id.0 as usize)
                    .is_some_and(|f| f.kind == sunbeam_ir::FunctionKind::Async)
                {
                    return Ok(false);
                }
                if dinfo.uses_this {
                    return Ok(false);
                }
                let y_callee = self.capture_y(*cid)?;
                if !dinfo.has_env {
                    let guard = if binding.func_id == self.func.id {
                        None
                    } else {
                        Some(y_callee)
                    };
                    (
                        dinfo.decl.entry_label,
                        dinfo.num_params,
                        dinfo.direct_arity,
                        DirectEnv::None,
                        guard,
                    )
                } else if binding.func_id == self.func.id {
                    let Some(ye) = self.y_env else {
                        return Ok(false);
                    };
                    (
                        dinfo.decl.entry_label,
                        dinfo.num_params,
                        dinfo.direct_arity,
                        DirectEnv::SelfEnv(ye),
                        None,
                    )
                } else {
                    return Ok(false);
                }
            }
            _ => return Ok(false),
        };

        // 1-instruction TDZ safety guard: if an immutable binding has not yet executed its
        // `VarDecl` (value is still `undefined`), route to `sunbeam_rt:call*` to throw exact JS
        // `TypeError: undefined is not a function`.
        let guard_labels = guard_y.map(|yg| {
            let slow = self.new_label();
            let done = self.new_label();
            self.emit(Instruction::IsNeExact {
                fail: slow,
                a: Operand::Y(yg),
                b: Operand::atom("undefined"),
            });
            (slow, done)
        });

        // Evaluate arguments into x(0..num_params)
        let mut all_simple = arg_exprs.len() <= num_params;
        let mut simple_ops = Vec::with_capacity(arg_exprs.len());
        if all_simple {
            for e in &arg_exprs {
                if let Some(op) = self.try_simple_operand(e) {
                    simple_ops.push(op);
                } else {
                    all_simple = false;
                    break;
                }
            }
        }

        if all_simple {
            for (i, op) in simple_ops.into_iter().enumerate() {
                self.emit_move(op, Reg::X(i as u32));
            }
            for i in arg_exprs.len()..num_params {
                self.emit_move(Operand::atom("undefined"), Reg::X(i as u32));
            }
        } else {
            let keep = arg_exprs.len().min(num_params);
            let mut y_args = Vec::with_capacity(keep);
            for e in &arg_exprs[..keep] {
                let y = self.alloc_temp();
                self.emit_expr(e)?;
                self.emit_move(Operand::X(0), Reg::Y(y));
                y_args.push(y);
            }
            // Evaluate any extra arguments beyond formal arity for JS side effects and discard.
            for extra in &arg_exprs[keep..] {
                self.emit_expr(extra)?;
            }
            for (i, y) in y_args.iter().enumerate() {
                self.emit_move(Operand::Y(*y), Reg::X(i as u32));
            }
            for i in keep..num_params {
                self.emit_move(Operand::atom("undefined"), Reg::X(i as u32));
            }
            for y in y_args.into_iter().rev() {
                self.free_temp(y);
            }
        }

        // Load EnvTuple into x(num_params) if target captures free variables.
        match env_plan {
            DirectEnv::None => {}
            DirectEnv::SelfEnv(ye) => {
                self.emit_move(Operand::Y(ye), Reg::X(num_params as u32));
            }
            DirectEnv::Build(caps) => {
                let mut ops = Vec::with_capacity(caps.len());
                for cap in &caps {
                    match cap {
                        CaptureSource::ParentLocal(lid) => {
                            ops.push(Operand::Y(self.local_y(*lid)?));
                        }
                        CaptureSource::ParentCapture(cid) => {
                            ops.push(Operand::Y(self.capture_y(*cid)?));
                        }
                        CaptureSource::ParentThis => {
                            ops.push(Operand::Y(self.y_this));
                        }
                    }
                }
                self.emit_test_heap(caps.len() as u32 + 1, num_params as u32);
                self.emit(Instruction::PutTuple2 {
                    dst: Reg::X(num_params as u32),
                    elements: ops,
                });
            }
        }

        self.emit(Instruction::Call {
            arity: direct_arity,
            label: direct_label,
        });

        if let Some((slow_lbl, done_lbl)) = guard_labels {
            self.emit_jump(done_lbl);
            self.emit_label(slow_lbl);
            if let Some(fixed_args) = Self::extract_fixed_call_args(args) {
                self.emit_call_fixed_with(callee, &fixed_args, "call")?;
            } else {
                let y_callee = self.alloc_temp();
                self.emit_expr(callee)?;
                self.emit_move(Operand::X(0), Reg::Y(y_callee));
                self.emit_call_args_into_x0(args)?;
                self.emit_move(Operand::X(0), Reg::X(2));
                self.emit_move(Operand::Y(y_callee), Reg::X(0));
                self.emit_move(Operand::atom("undefined"), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "call", 3);
                self.free_temp(y_callee);
            }
            self.emit_label(done_lbl);
        }

        Ok(true)
    }

    /// Extract 0..=3 non-spread argument expressions for zero-list-alloc `call0..3` / `call_method0..3`.
    fn extract_fixed_call_args(args: &[IrCallArg]) -> Option<Vec<&IrExpr>> {
        if args.len() > 3 {
            return None;
        }
        let mut out = Vec::with_capacity(args.len());
        for a in args {
            match a {
                IrCallArg::Expr(e) => out.push(e),
                IrCallArg::Spread(_) => return None,
            }
        }
        Some(out)
    }

    /// Emit a zero-list-allocation call (`sunbeam_rt:call0/2` .. `call3/5`) for 0..=3 fixed args.
    pub(crate) fn emit_call_expr_with_prefix(
        &mut self,
        callee: &IrExpr,
        args: &[IrCallArg],
        prefix: &str,
    ) -> Result<(), CodegenError> {
        if let Some(fixed_args) = Self::extract_fixed_call_args(args) {
            self.emit_call_fixed_with(callee, &fixed_args, prefix)?;
        } else if let (Some(callee_op), Some(const_args)) = (
            self.try_simple_operand(callee),
            Self::try_const_call_args(args),
        ) {
            self.emit_move(callee_op, Reg::X(0));
            self.emit_move(Operand::atom("undefined"), Reg::X(1));
            self.emit_move(const_args, Reg::X(2));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
        } else if let (Some(callee_op), Some(arg_ops)) = (
            self.try_simple_operand(callee),
            self.try_simple_call_args(args),
        ) {
            self.emit_list_from_operands_into(&arg_ops, Reg::X(2));
            self.emit_move(callee_op, Reg::X(0));
            self.emit_move(Operand::atom("undefined"), Reg::X(1));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
        } else {
            let y_callee = self.alloc_temp();
            self.emit_expr(callee)?;
            self.emit_move(Operand::X(0), Reg::Y(y_callee));
            self.emit_call_args_into_x0(args)?;
            self.emit_move(Operand::X(0), Reg::X(2));
            self.emit_move(Operand::Y(y_callee), Reg::X(0));
            self.emit_move(Operand::atom("undefined"), Reg::X(1));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
            self.free_temp(y_callee);
        }
        Ok(())
    }

    pub(crate) fn emit_method_call_expr_with_prefix(
        &mut self,
        object: &IrExpr,
        property: &IrExpr,
        args: &[IrCallArg],
        prefix: &str,
    ) -> Result<(), CodegenError> {
        if let Some(fixed_args) = Self::extract_fixed_call_args(args) {
            self.emit_method_call_fixed_with(object, property, &fixed_args, prefix)?;
        } else if let (Some(obj_op), Some(prop_op), Some(const_args)) = (
            self.try_simple_operand(object),
            self.try_simple_operand(property),
            Self::try_const_call_args(args),
        ) {
            self.emit_move(obj_op, Reg::X(0));
            self.emit_move(prop_op, Reg::X(1));
            self.emit_move(const_args, Reg::X(2));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
        } else if let (Some(obj_op), Some(prop_op), Some(arg_ops)) = (
            self.try_simple_operand(object),
            self.try_simple_operand(property),
            self.try_simple_call_args(args),
        ) {
            self.emit_list_from_operands_into(&arg_ops, Reg::X(2));
            self.emit_move(obj_op, Reg::X(0));
            self.emit_move(prop_op, Reg::X(1));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
        } else if let (Some(prop_op), Some(const_args)) = (
            self.try_simple_operand(property),
            Self::try_const_call_args(args),
        ) {
            self.emit_expr(object)?;
            self.emit_move(prop_op, Reg::X(1));
            self.emit_move(const_args, Reg::X(2));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
        } else if let Some(prop_op) = self.try_simple_operand(property) {
            let y_obj = self.alloc_temp();
            self.emit_expr(object)?;
            self.emit_move(Operand::X(0), Reg::Y(y_obj));
            self.emit_call_args_into_x0(args)?;
            self.emit_move(Operand::X(0), Reg::X(2));
            self.emit_move(Operand::Y(y_obj), Reg::X(0));
            self.emit_move(prop_op, Reg::X(1));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
            self.free_temp(y_obj);
        } else {
            let y_obj = self.alloc_temp();
            let y_prop = self.alloc_temp();
            self.emit_expr(object)?;
            self.emit_move(Operand::X(0), Reg::Y(y_obj));
            self.emit_expr(property)?;
            self.emit_move(Operand::X(0), Reg::Y(y_prop));
            self.emit_call_args_into_x0(args)?;
            self.emit_move(Operand::X(0), Reg::X(2));
            self.emit_move(Operand::Y(y_obj), Reg::X(0));
            self.emit_move(Operand::Y(y_prop), Reg::X(1));
            self.emit_call_ext("sunbeam_rt", prefix, 3);
            self.free_temp(y_prop);
            self.free_temp(y_obj);
        }
        Ok(())
    }

    fn emit_call_fixed_with(
        &mut self,
        callee: &IrExpr,
        args: &[&IrExpr],
        prefix: &str,
    ) -> Result<(), CodegenError> {
        let n = args.len();
        let fn_name = format!("{prefix}{n}");
        let arity = 2 + n as u32;

        // 0-arg call: evaluate callee straight into x0 with zero Y spills!
        if n == 0 {
            self.emit_expr(callee)?;
            self.emit_move(Operand::atom("undefined"), Reg::X(1));
            self.emit_call_ext("sunbeam_rt", &fn_name, arity);
            return Ok(());
        }

        // Fast zero-spill path: callee and all args are side-effect-free Y/literal operands.
        if let Some(callee_op) = self.try_simple_operand(callee) {
            let mut arg_ops = Vec::with_capacity(n);
            let mut all_simple = true;
            for a in args {
                if let Some(op) = self.try_simple_operand(a) {
                    arg_ops.push(op);
                } else {
                    all_simple = false;
                    break;
                }
            }
            if all_simple {
                self.emit_move(callee_op, Reg::X(0));
                self.emit_move(Operand::atom("undefined"), Reg::X(1));
                for (i, op) in arg_ops.into_iter().enumerate() {
                    self.emit_move(op, Reg::X(2 + i as u32));
                }
                self.emit_call_ext("sunbeam_rt", &fn_name, arity);
                return Ok(());
            }
        }

        // General 1..=3 arg path: preserve exact JS left-to-right eval order with zero list allocation.
        let y_callee = self.alloc_temp();
        self.emit_expr(callee)?;
        self.emit_move(Operand::X(0), Reg::Y(y_callee));

        let mut y_args = Vec::with_capacity(n - 1);
        for arg in &args[..n - 1] {
            let y = self.alloc_temp();
            self.emit_expr(arg)?;
            self.emit_move(Operand::X(0), Reg::Y(y));
            y_args.push(y);
        }

        // Evaluate last arg directly into x(2 + n - 1) without spilling!
        self.emit_expr(args[n - 1])?;
        self.emit_move(Operand::X(0), Reg::X(2 + (n - 1) as u32));

        self.emit_move(Operand::Y(y_callee), Reg::X(0));
        self.emit_move(Operand::atom("undefined"), Reg::X(1));
        for (i, y) in y_args.iter().enumerate() {
            self.emit_move(Operand::Y(*y), Reg::X(2 + i as u32));
        }
        self.emit_call_ext("sunbeam_rt", &fn_name, arity);

        for y in y_args.into_iter().rev() {
            self.free_temp(y);
        }
        self.free_temp(y_callee);
        Ok(())
    }

    /// Emit a zero-list-allocation method call (`<prefix>0/2` .. `<prefix>3/5`) for 0..=3 fixed args.
    fn emit_method_call_fixed_with(
        &mut self,
        object: &IrExpr,
        property: &IrExpr,
        args: &[&IrExpr],
        prefix: &str,
    ) -> Result<(), CodegenError> {
        let n = args.len();
        let fn_name = format!("{prefix}{n}");
        let arity = 2 + n as u32;

        // Fast zero-spill path: object, property, and all args are side-effect-free Y/literal operands.
        if let (Some(obj_op), Some(prop_op)) = (
            self.try_simple_operand(object),
            self.try_simple_operand(property),
        ) {
            let mut arg_ops = Vec::with_capacity(n);
            let mut all_simple = true;
            for a in args {
                if let Some(op) = self.try_simple_operand(a) {
                    arg_ops.push(op);
                } else {
                    all_simple = false;
                    break;
                }
            }
            if all_simple {
                self.emit_move(obj_op, Reg::X(0));
                self.emit_move(prop_op, Reg::X(1));
                for (i, op) in arg_ops.into_iter().enumerate() {
                    self.emit_move(op, Reg::X(2 + i as u32));
                }
                self.emit_call_ext("sunbeam_rt", &fn_name, arity);
                return Ok(());
            }
        }

        // Zero-spill 0-arg method call with constant property name (e.g. `expr.toString()`).
        if n == 0 {
            if let Some(prop_const) = Self::try_const_etf(property) {
                self.emit_expr(object)?;
                self.emit_move(Operand::Literal(prop_const), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", &fn_name, arity);
                return Ok(());
            }
        }

        // General 0..=3 arg path: preserve exact JS eval order (object -> property -> args) with zero list allocation.
        let y_obj = self.alloc_temp();
        self.emit_expr(object)?;
        self.emit_move(Operand::X(0), Reg::Y(y_obj));

        let (prop_const_opt, y_prop_opt) = if let Some(c) = Self::try_const_etf(property) {
            (Some(Operand::Literal(c)), None)
        } else {
            let yp = self.alloc_temp();
            self.emit_expr(property)?;
            self.emit_move(Operand::X(0), Reg::Y(yp));
            (None, Some(yp))
        };

        let mut y_args = Vec::with_capacity(n.saturating_sub(1));
        if n > 0 {
            for arg in &args[..n - 1] {
                let y = self.alloc_temp();
                self.emit_expr(arg)?;
                self.emit_move(Operand::X(0), Reg::Y(y));
                y_args.push(y);
            }
            // Evaluate last arg directly into x(2 + n - 1) without spilling!
            self.emit_expr(args[n - 1])?;
            self.emit_move(Operand::X(0), Reg::X(2 + (n - 1) as u32));
        }

        self.emit_move(Operand::Y(y_obj), Reg::X(0));
        if let Some(prop_op) = prop_const_opt {
            self.emit_move(prop_op, Reg::X(1));
        } else if let Some(yp) = y_prop_opt {
            self.emit_move(Operand::Y(yp), Reg::X(1));
        }
        for (i, y) in y_args.iter().enumerate() {
            self.emit_move(Operand::Y(*y), Reg::X(2 + i as u32));
        }
        self.emit_call_ext("sunbeam_rt", &fn_name, arity);

        for y in y_args.into_iter().rev() {
            self.free_temp(y);
        }
        if let Some(yp) = y_prop_opt {
            self.free_temp(yp);
        }
        self.free_temp(y_obj);
        Ok(())
    }

    /// Evaluate call arguments into an Erlang list in `x0` (handling `Spread` via `sunbeam_js:spread_args/1`).
    fn emit_call_args_into_x0(&mut self, args: &[IrCallArg]) -> Result<(), CodegenError> {
        if let Some(const_list) = Self::try_const_call_args(args) {
            self.emit_move(const_list, Reg::X(0));
            return Ok(());
        }
        if let Some(ops) = self.try_simple_call_args(args) {
            self.emit_list_from_operands_into(&ops, Reg::X(0));
            return Ok(());
        }

        let has_spread = args.iter().any(|a| matches!(a, IrCallArg::Spread(_)));
        if !has_spread {
            let mut ys = Vec::with_capacity(args.len());
            for arg in args {
                if let IrCallArg::Expr(e) = arg {
                    let y = self.alloc_temp();
                    self.emit_expr(e)?;
                    self.emit_move(Operand::X(0), Reg::Y(y));
                    ys.push(y);
                }
            }
            self.emit_list_from_y_slots(&ys);
            for y in ys.into_iter().rev() {
                self.free_temp(y);
            }
        } else {
            let mut parts: Vec<(bool, u32)> = Vec::with_capacity(args.len());
            for arg in args {
                let y = self.alloc_temp();
                let is_spread = match arg {
                    IrCallArg::Expr(e) => {
                        self.emit_expr(e)?;
                        false
                    }
                    IrCallArg::Spread(e) => {
                        self.emit_expr(e)?;
                        true
                    }
                };
                self.emit_move(Operand::X(0), Reg::Y(y));
                parts.push((is_spread, y));
            }

            // Build `[{val, V} | {spread, Iter}, ...]` in one `test_heap` allocation
            // (3 words per 2-tuple + 2 words per cons cell = 5 words per item)
            self.emit_test_heap((parts.len() as u32) * 5, 0);
            self.emit_move(Operand::Nil, Reg::X(0));
            for &(is_spread, y) in parts.iter().rev() {
                let tag = if is_spread { "spread" } else { "val" };
                self.emit(Instruction::PutTuple2 {
                    dst: Reg::X(1),
                    elements: vec![Operand::atom(tag), Operand::Y(y)],
                });
                self.emit(Instruction::PutList {
                    head: Operand::X(1),
                    tail: Operand::X(0),
                    dst: Reg::X(0),
                });
            }
            self.emit_call_ext("sunbeam_js", "spread_args", 1);

            for (_, y) in parts.into_iter().rev() {
                self.free_temp(y);
            }
        }
        Ok(())
    }

    fn emit_optional_chain(
        &mut self,
        base: &IrExpr,
        chain: &[IrOptionalOp],
        await_last: bool,
    ) -> Result<(), CodegenError> {
        let y_val = self.alloc_temp();
        let y_this = self.alloc_temp();
        let undef_lbl = self.new_label();
        let done_lbl = self.new_label();

        // Preserve receiver `this` for `obj.method?.(args)` where `base` is `Member` and first op is `Call`.
        if let (
            IrExprKind::Member { object, property },
            Some(IrOptionalOp::Call { .. }),
        ) = (&base.kind, chain.first())
        {
            self.emit_expr(object)?;
            self.emit_move(Operand::X(0), Reg::Y(y_this));
            self.emit_expr(property)?;
            self.emit_move(Operand::X(0), Reg::X(1));
            self.emit_move(Operand::Y(y_this), Reg::X(0));
            self.emit_call_ext("sunbeam_js", "get_prop", 2);
            self.emit_move(Operand::X(0), Reg::Y(y_val));
        } else {
            self.emit_expr(base)?;
            self.emit_move(Operand::X(0), Reg::Y(y_val));
            self.emit_move(Operand::atom("undefined"), Reg::Y(y_this));
        }

        let last_idx = chain.len().saturating_sub(1);
        for (idx, op) in chain.iter().enumerate() {
            match op {
                IrOptionalOp::Member { property, optional } => {
                    if *optional {
                        self.emit_jump_if_nullish(Operand::Y(y_val), undef_lbl);
                    }
                    self.emit_move(Operand::Y(y_val), Reg::Y(y_this));
                    if let Some(prop_op) = self.try_simple_operand(property) {
                        self.emit_move(Operand::Y(y_val), Reg::X(0));
                        self.emit_move(prop_op, Reg::X(1));
                    } else {
                        self.emit_expr(property)?;
                        self.emit_move(Operand::X(0), Reg::X(1));
                        self.emit_move(Operand::Y(y_val), Reg::X(0));
                    }
                    self.emit_call_ext("sunbeam_js", "get_prop", 2);
                    self.emit_move(Operand::X(0), Reg::Y(y_val));
                }
                IrOptionalOp::Call { args, optional } => {
                    if *optional {
                        self.emit_jump_if_nullish(Operand::Y(y_val), undef_lbl);
                    }
                    self.emit_call_args_into_x0(args)?;
                    self.emit_move(Operand::X(0), Reg::X(2));
                    self.emit_move(Operand::Y(y_val), Reg::X(0));
                    self.emit_move(Operand::Y(y_this), Reg::X(1));
                    let call_fn = if await_last && idx == last_idx {
                        "call_await"
                    } else {
                        "call"
                    };
                    self.emit_call_ext("sunbeam_rt", call_fn, 3);
                    self.emit_move(Operand::X(0), Reg::Y(y_val));
                    self.emit_move(Operand::atom("undefined"), Reg::Y(y_this));
                }
            }
        }

        self.emit_jump(done_lbl);

        self.emit_label(undef_lbl);
        if await_last {
            self.emit_move(Operand::atom("undefined"), Reg::X(0));
            self.emit_call_ext("sunbeam_rt", "await", 1);
            self.emit_move(Operand::X(0), Reg::Y(y_val));
        } else {
            self.emit_move(Operand::atom("undefined"), Reg::Y(y_val));
        }
        self.emit_jump(done_lbl);

        self.emit_label(done_lbl);
        self.emit_move(Operand::Y(y_val), Reg::X(0));
        self.free_temp(y_this);
        self.free_temp(y_val);
        Ok(())
    }

    /// Evaluate `left op right` with inline BEAM JIT fast paths for integers/strings/atoms.
    fn emit_binary_expr(
        &mut self,
        op: BinaryOp,
        left: &IrExpr,
        right: &IrExpr,
    ) -> Result<(), CodegenError> {
        // Compile-time exact atom equality (`x === undefined`, `x !== null`, `x === true`, etc.)
        if matches!(op, BinaryOp::StrictEq | BinaryOp::StrictNeq) {
            let is_eq = op == BinaryOp::StrictEq;
            if let Some(atom_op) = Self::exact_atom_operand(right) {
                self.emit_expr(left)?;
                let false_lbl = self.new_label();
                let done_lbl = self.new_label();
                if is_eq {
                    self.emit(Instruction::IsEqExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: atom_op,
                    });
                } else {
                    self.emit(Instruction::IsNeExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: atom_op,
                    });
                }
                self.emit_move(Operand::atom("true"), Reg::X(0));
                self.emit_jump(done_lbl);
                self.emit_label(false_lbl);
                self.emit_move(Operand::atom("false"), Reg::X(0));
                self.emit_label(done_lbl);
                return Ok(());
            }
            if let Some(atom_op) = Self::exact_atom_operand(left) {
                self.emit_expr(right)?;
                let false_lbl = self.new_label();
                let done_lbl = self.new_label();
                if is_eq {
                    self.emit(Instruction::IsEqExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: atom_op,
                    });
                } else {
                    self.emit(Instruction::IsNeExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: atom_op,
                    });
                }
                self.emit_move(Operand::atom("true"), Reg::X(0));
                self.emit_jump(done_lbl);
                self.emit_label(false_lbl);
                self.emit_move(Operand::atom("false"), Reg::X(0));
                self.emit_label(done_lbl);
                return Ok(());
            }
        }

        self.emit_pair_into_x0_x1(left, right)?;
        self.emit_binary_op_call(op);
        Ok(())
    }

    /// Execute `x0 op x1 -> x0` using inline BEAM JIT integer/bitwise/comparison fast paths,
    /// falling back to `sunbeam_js` for floats, strings, objects, bigints, and edge cases.
    fn emit_binary_op_call(&mut self, op: BinaryOp) {
        match op {
            BinaryOp::Add | BinaryOp::Sub => {
                let bif = match op {
                    BinaryOp::Add => "+",
                    BinaryOp::Sub => "-",
                    _ => unreachable!(),
                };
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit_guard_safe_add_int(slow_lbl, Operand::X(0));
                self.emit_guard_safe_add_int(slow_lbl, Operand::X(1));
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: bif.to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::Mul => {
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit_guard_safe_mul_int(slow_lbl, Operand::X(0));
                self.emit_guard_safe_mul_int(slow_lbl, Operand::X(1));
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "*".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::Rem => {
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                // Guard x0 >= 0 (avoid `-0.0` on negative dividend divisible by divisor) and x1 != 0
                self.emit(Instruction::IsGe {
                    fail: slow_lbl,
                    a: Operand::X(0),
                    b: Operand::Int(0),
                });
                self.emit(Instruction::IsNeExact {
                    fail: slow_lbl,
                    a: Operand::X(1),
                    b: Operand::Int(0),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "rem".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::BitAnd | BinaryOp::BitOr | BinaryOp::BitXor => {
                let bif = match op {
                    BinaryOp::BitAnd => "band",
                    BinaryOp::BitOr => "bor",
                    BinaryOp::BitXor => "bxor",
                    _ => unreachable!(),
                };
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                // Handles ALL integers (including unsigned 32-bit `0..0xFFFFFFFF`!) via mod-2^32 sign-extend
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: bif.to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 1,
                    bif: "band".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::Int(0xFFFF_FFFF),
                    dst: Reg::X(0),
                });
                self.emit_sign_extend_u32_x0();
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::Shr => {
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit_guard_int32(slow_lbl, Operand::X(0));
                self.emit_guard_shift32(slow_lbl, Operand::X(1));
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "bsr".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::Shl => {
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit_guard_shift32(slow_lbl, Operand::X(1));
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "bsl".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 1,
                    bif: "band".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::Int(0xFFFF_FFFF),
                    dst: Reg::X(0),
                });
                self.emit_sign_extend_u32_x0();
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::Ushr => {
                let slow_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit_guard_shift32(slow_lbl, Operand::X(1));
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "band".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::Int(0xFFFF_FFFF),
                    dst: Reg::X(0),
                });
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 2,
                    bif: "bsr".to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::X(1),
                    dst: Reg::X(0),
                });
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::Lt | BinaryOp::Lte | BinaryOp::Gt | BinaryOp::Gte => {
                let slow_lbl = self.new_label();
                let false_lbl = self.new_label();
                let done_lbl = self.new_label();
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                match op {
                    BinaryOp::Lt => self.emit(Instruction::IsLt {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    }),
                    BinaryOp::Gte => self.emit(Instruction::IsGe {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    }),
                    BinaryOp::Gt => self.emit(Instruction::IsLt {
                        fail: false_lbl,
                        a: Operand::X(1),
                        b: Operand::X(0),
                    }),
                    BinaryOp::Lte => self.emit(Instruction::IsGe {
                        fail: false_lbl,
                        a: Operand::X(1),
                        b: Operand::X(0),
                    }),
                    _ => unreachable!(),
                }
                self.emit_move(Operand::atom("true"), Reg::X(0));
                self.emit_jump(done_lbl);
                self.emit_label(false_lbl);
                self.emit_move(Operand::atom("false"), Reg::X(0));
                self.emit_jump(done_lbl);
                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            BinaryOp::StrictEq | BinaryOp::StrictNeq => {
                let is_eq = op == BinaryOp::StrictEq;
                let try_bin_lbl = self.new_label();
                let slow_lbl = self.new_label();
                let false_lbl = self.new_label();
                let done_lbl = self.new_label();

                self.emit(Instruction::IsInteger {
                    fail: try_bin_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsInteger {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                if is_eq {
                    self.emit(Instruction::IsEqExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                } else {
                    self.emit(Instruction::IsNeExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                }
                self.emit_move(Operand::atom("true"), Reg::X(0));
                self.emit_jump(done_lbl);

                self.emit_label(try_bin_lbl);
                self.emit(Instruction::IsBinary {
                    fail: slow_lbl,
                    src: Operand::X(0),
                });
                self.emit(Instruction::IsBinary {
                    fail: slow_lbl,
                    src: Operand::X(1),
                });
                if is_eq {
                    self.emit(Instruction::IsEqExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                } else {
                    self.emit(Instruction::IsNeExact {
                        fail: false_lbl,
                        a: Operand::X(0),
                        b: Operand::X(1),
                    });
                }
                self.emit_move(Operand::atom("true"), Reg::X(0));
                self.emit_jump(done_lbl);

                self.emit_label(false_lbl);
                self.emit_move(Operand::atom("false"), Reg::X(0));
                self.emit_jump(done_lbl);

                self.emit_label(slow_lbl);
                self.emit_binary_op_fallback(op);
                self.emit_label(done_lbl);
            }
            _ => self.emit_binary_op_fallback(op),
        }
    }

    fn emit_binary_op_fallback(&mut self, op: BinaryOp) {
        let fun = match op {
            BinaryOp::Add => "add",
            BinaryOp::Sub => "sub",
            BinaryOp::Mul => "mul",
            BinaryOp::Div => "div_op",
            BinaryOp::Rem => "rem_op",
            BinaryOp::Pow => "pow",
            BinaryOp::BitAnd => "bit_and",
            BinaryOp::BitOr => "bit_or",
            BinaryOp::BitXor => "bit_xor",
            BinaryOp::Shl => "shl",
            BinaryOp::Shr => "shr",
            BinaryOp::Ushr => "ushr",
            BinaryOp::Eq => "eq",
            BinaryOp::Neq => "neq",
            BinaryOp::StrictEq => "strict_eq",
            BinaryOp::StrictNeq => "strict_neq",
            BinaryOp::Lt => "lt",
            BinaryOp::Lte => "lte",
            BinaryOp::Gt => "gt",
            BinaryOp::Gte => "gte",
            BinaryOp::In => "has_prop",
            BinaryOp::Instanceof => "instanceof",
        };
        self.emit_call_ext("sunbeam_js", fun, 2);
    }

    fn emit_logical(
        &mut self,
        op: LogicalOp,
        left: &IrExpr,
        right: &IrExpr,
    ) -> Result<(), CodegenError> {
        let y_left = self.alloc_temp();
        let done_lbl = self.new_label();

        self.emit_expr(left)?;
        self.emit_move(Operand::X(0), Reg::Y(y_left));

        match op {
            LogicalOp::And => {
                if Self::is_known_bool(left) {
                    self.emit(Instruction::IsEqExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("true"),
                    });
                } else {
                    let eval_rhs = self.new_label();
                    self.emit(Instruction::IsNeExact {
                        fail: eval_rhs,
                        a: Operand::X(0),
                        b: Operand::atom("true"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("false"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("undefined"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("null"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::Int(0),
                    });
                    self.emit_call_ext("sunbeam_js", "to_bool", 1);
                    self.emit(Instruction::IsEqExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("true"),
                    });
                    self.emit_label(eval_rhs);
                }
            }
            LogicalOp::Or => {
                if Self::is_known_bool(left) {
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("true"),
                    });
                } else {
                    let eval_rhs = self.new_label();
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("true"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: eval_rhs,
                        a: Operand::X(0),
                        b: Operand::atom("false"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: eval_rhs,
                        a: Operand::X(0),
                        b: Operand::atom("undefined"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: eval_rhs,
                        a: Operand::X(0),
                        b: Operand::atom("null"),
                    });
                    self.emit(Instruction::IsNeExact {
                        fail: eval_rhs,
                        a: Operand::X(0),
                        b: Operand::Int(0),
                    });
                    self.emit_call_ext("sunbeam_js", "to_bool", 1);
                    self.emit(Instruction::IsNeExact {
                        fail: done_lbl,
                        a: Operand::X(0),
                        b: Operand::atom("true"),
                    });
                    self.emit_label(eval_rhs);
                }
            }
            LogicalOp::NullishCoalesce => {
                // Inline: short-circuit to `done_lbl` if `x0` is neither `undefined` nor `null`
                self.emit_jump_if_not_nullish(Operand::X(0), done_lbl);
            }
        }

        self.emit_expr(right)?;
        self.emit_move(Operand::X(0), Reg::Y(y_left));
        if !self.terminated {
            self.emit_jump(done_lbl);
        }

        self.emit_label(done_lbl);
        self.emit_move(Operand::Y(y_left), Reg::X(0));
        self.free_temp(y_left);
        Ok(())
    }

    // --- Assignment helpers ---

    fn eval_target(&mut self, target: &IrAssignTarget) -> Result<EvaluatedTarget, CodegenError> {
        match target {
            IrAssignTarget::Local(id) => Ok(EvaluatedTarget::Local(self.local_y(*id)?)),
            IrAssignTarget::CellLocal(id) => Ok(EvaluatedTarget::CellLocal(self.local_y(*id)?)),
            IrAssignTarget::Capture(id) => Ok(EvaluatedTarget::Capture(self.capture_y(*id)?)),
            IrAssignTarget::CellCapture(id) => {
                Ok(EvaluatedTarget::CellCapture(self.capture_y(*id)?))
            }
            IrAssignTarget::Global(name) => Ok(EvaluatedTarget::Global(name.clone())),
            IrAssignTarget::Member { object, property } => {
                let y_obj = self.alloc_temp();
                let y_prop = self.alloc_temp();
                self.emit_expr(object)?;
                self.emit_move(Operand::X(0), Reg::Y(y_obj));
                self.emit_expr(property)?;
                self.emit_move(Operand::X(0), Reg::Y(y_prop));
                Ok(EvaluatedTarget::Member { y_obj, y_prop })
            }
            IrAssignTarget::PrivateMember {
                object,
                class_brand,
                field,
            } => {
                let y_obj = self.alloc_temp();
                self.emit_expr(object)?;
                self.emit_move(Operand::X(0), Reg::Y(y_obj));
                Ok(EvaluatedTarget::PrivateMember {
                    y_obj,
                    brand: class_brand.clone(),
                    field: field.clone(),
                })
            }
            IrAssignTarget::SuperMember {
                super_class,
                property,
            } => {
                let y_super = self.alloc_temp();
                let y_prop = self.alloc_temp();
                self.emit_expr(super_class)?;
                self.emit_move(Operand::X(0), Reg::Y(y_super));
                self.emit_expr(property)?;
                self.emit_move(Operand::X(0), Reg::Y(y_prop));
                Ok(EvaluatedTarget::SuperMember { y_super, y_prop })
            }
            IrAssignTarget::Discard => Ok(EvaluatedTarget::Discard),
        }
    }

    fn read_evaluated_target(&mut self, target: &EvaluatedTarget) {
        match target {
            EvaluatedTarget::Local(y) | EvaluatedTarget::Capture(y) => {
                self.emit_move(Operand::Y(*y), Reg::X(0));
            }
            EvaluatedTarget::CellLocal(y) | EvaluatedTarget::CellCapture(y) => {
                self.emit_move(Operand::Y(*y), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cell_get", 1);
            }
            EvaluatedTarget::Global(name) => {
                self.emit_move(Operand::string(name), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "get_global", 1);
            }
            EvaluatedTarget::Member { y_obj, y_prop } => {
                self.emit_move(Operand::Y(*y_obj), Reg::X(0));
                self.emit_move(Operand::Y(*y_prop), Reg::X(1));
                self.emit_call_ext("sunbeam_js", "get_prop", 2);
            }
            EvaluatedTarget::PrivateMember {
                y_obj,
                brand,
                field,
            } => {
                self.emit_move(Operand::Y(*y_obj), Reg::X(0));
                self.emit_move(Operand::string(brand), Reg::X(1));
                self.emit_move(Operand::string(field), Reg::X(2));
                self.emit_call_ext("sunbeam_js", "get_private", 3);
            }
            EvaluatedTarget::SuperMember { y_super, y_prop } => {
                self.emit_move(Operand::Y(*y_super), Reg::X(0));
                self.emit_move(Operand::Y(self.y_this), Reg::X(1));
                self.emit_move(Operand::Y(*y_prop), Reg::X(2));
                self.emit_call_ext("sunbeam_rt", "get_super_prop", 3);
            }
            EvaluatedTarget::Discard => {
                self.emit_move(Operand::atom("undefined"), Reg::X(0));
            }
        }
    }

    /// Store `y_val` into `target` and leave the stored value in `x0`.
    fn write_evaluated_target(&mut self, target: &EvaluatedTarget, y_val: u32) {
        match target {
            EvaluatedTarget::Local(y) | EvaluatedTarget::Capture(y) => {
                self.emit_move(Operand::Y(y_val), Reg::Y(*y));
                self.emit_move(Operand::Y(y_val), Reg::X(0));
            }
            EvaluatedTarget::CellLocal(y) | EvaluatedTarget::CellCapture(y) => {
                self.emit_move(Operand::Y(*y), Reg::X(0));
                self.emit_move(Operand::Y(y_val), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "cell_set", 2);
            }
            EvaluatedTarget::Global(name) => {
                self.emit_move(Operand::string(name), Reg::X(0));
                self.emit_move(Operand::Y(y_val), Reg::X(1));
                self.emit_call_ext("sunbeam_rt", "set_global", 2);
            }
            EvaluatedTarget::Member { y_obj, y_prop } => {
                self.emit_move(Operand::Y(*y_obj), Reg::X(0));
                self.emit_move(Operand::Y(*y_prop), Reg::X(1));
                self.emit_move(Operand::Y(y_val), Reg::X(2));
                self.emit_call_ext("sunbeam_js", "set_prop", 3);
            }
            EvaluatedTarget::PrivateMember {
                y_obj,
                brand,
                field,
            } => {
                self.emit_move(Operand::Y(*y_obj), Reg::X(0));
                self.emit_move(Operand::string(brand), Reg::X(1));
                self.emit_move(Operand::string(field), Reg::X(2));
                self.emit_move(Operand::Y(y_val), Reg::X(3));
                self.emit_call_ext("sunbeam_js", "set_private", 4);
            }
            EvaluatedTarget::SuperMember { y_super, y_prop } => {
                self.emit_move(Operand::Y(*y_super), Reg::X(0));
                self.emit_move(Operand::Y(self.y_this), Reg::X(1));
                self.emit_move(Operand::Y(*y_prop), Reg::X(2));
                self.emit_move(Operand::Y(y_val), Reg::X(3));
                self.emit_call_ext("sunbeam_rt", "set_super_prop", 4);
            }
            EvaluatedTarget::Discard => {
                self.emit_move(Operand::Y(y_val), Reg::X(0));
            }
        }
    }

    fn free_evaluated_target(&mut self, target: EvaluatedTarget) {
        match target {
            EvaluatedTarget::Member { y_obj, y_prop } => {
                self.free_temp(y_prop);
                self.free_temp(y_obj);
            }
            EvaluatedTarget::PrivateMember { y_obj, .. } => {
                self.free_temp(y_obj);
            }
            EvaluatedTarget::SuperMember { y_super, y_prop } => {
                self.free_temp(y_prop);
                self.free_temp(y_super);
            }
            _ => {}
        }
    }

    /// Assign an already-evaluated value in `y_val` to `target` (used by `for-in` / `for-of`).
    pub(crate) fn emit_assign_y_to_target(
        &mut self,
        target: &IrAssignTarget,
        y_val: u32,
    ) -> Result<(), CodegenError> {
        let eval_t = self.eval_target(target)?;
        self.write_evaluated_target(&eval_t, y_val);
        self.free_evaluated_target(eval_t);
        Ok(())
    }

    fn emit_assign(
        &mut self,
        target: &IrAssignTarget,
        value: &IrExpr,
    ) -> Result<(), CodegenError> {
        // Fast paths avoiding temp Y spills for direct local/capture/cell/member assignments
        match target {
            IrAssignTarget::Local(id) => {
                let y = self.local_y(*id)?;
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::Y(y));
                return Ok(());
            }
            IrAssignTarget::Capture(id) => {
                let y = self.capture_y(*id)?;
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::Y(y));
                return Ok(());
            }
            IrAssignTarget::CellLocal(id) => {
                let y = self.local_y(*id)?;
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::X(1));
                self.emit_move(Operand::Y(y), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cell_set", 2);
                return Ok(());
            }
            IrAssignTarget::CellCapture(id) => {
                let y = self.capture_y(*id)?;
                self.emit_expr(value)?;
                self.emit_move(Operand::X(0), Reg::X(1));
                self.emit_move(Operand::Y(y), Reg::X(0));
                self.emit_call_ext("sunbeam_rt", "cell_set", 2);
                return Ok(());
            }
            IrAssignTarget::Member { object, property } => {
                // Zero-spill path when `value` is side-effect-free (or `object` is immutable `this` + const prop)
                if let (Some(obj_op), Some(prop_op), Some(val_op)) = (
                    self.try_simple_operand(object),
                    self.try_simple_operand(property),
                    self.try_simple_operand(value),
                ) {
                    self.emit_move(obj_op, Reg::X(0));
                    self.emit_move(prop_op, Reg::X(1));
                    self.emit_move(val_op, Reg::X(2));
                    self.emit_call_ext("sunbeam_js", "set_prop", 3);
                    return Ok(());
                } else if matches!(object.kind, IrExprKind::This) {
                    if let Some(prop_const) = Self::try_const_etf(property) {
                        self.emit_expr(value)?;
                        self.emit_move(Operand::X(0), Reg::X(2));
                        self.emit_move(Operand::Y(self.y_this), Reg::X(0));
                        self.emit_move(Operand::Literal(prop_const), Reg::X(1));
                        self.emit_call_ext("sunbeam_js", "set_prop", 3);
                        return Ok(());
                    }
                }
            }
            IrAssignTarget::Discard => {
                self.emit_expr(value)?;
                return Ok(());
            }
            _ => {}
        }

        let eval_t = self.eval_target(target)?;
        let y_val = self.alloc_temp();
        self.emit_expr(value)?;
        self.emit_move(Operand::X(0), Reg::Y(y_val));
        self.write_evaluated_target(&eval_t, y_val);
        self.free_temp(y_val);
        self.free_evaluated_target(eval_t);
        Ok(())
    }

    fn emit_compound_assign(
        &mut self,
        op: BinaryOp,
        target: &IrAssignTarget,
        value: &IrExpr,
    ) -> Result<(), CodegenError> {
        // Fast path for non-cell local with simple RHS (e.g. `sum += i`, `h |= 0`): zero temp Y spills!
        if let IrAssignTarget::Local(id) = target {
            if let Some(rhs_op) = self.try_simple_operand(value) {
                let y = self.local_y(*id)?;
                self.emit_move(Operand::Y(y), Reg::X(0));
                self.emit_move(rhs_op, Reg::X(1));
                self.emit_binary_op_call(op);
                self.emit_move(Operand::X(0), Reg::Y(y));
                return Ok(());
            }
        }

        // Atomic zero-race path for `cell += simple_rhs` (safe ints use `ets:update_counter`,
        // strings/floats fall back to `sunbeam_js:add/2`; simple RHS cannot mutate the cell before read).
        if matches!(op, BinaryOp::Add) {
            if let Some(cell_y) = match target {
                IrAssignTarget::CellLocal(id) => Some(self.local_y(*id)?),
                IrAssignTarget::CellCapture(id) => Some(self.capture_y(*id)?),
                _ => None,
            } {
                if let Some(rhs_op) = self.try_simple_operand(value) {
                    self.emit_move(Operand::Y(cell_y), Reg::X(0));
                    self.emit_move(rhs_op, Reg::X(1));
                    self.emit_call_ext("sunbeam_rt", "cell_add_assign", 2);
                    return Ok(());
                }
            }
        }

        // Atomic zero-race path for `cell -= k` with safe integer literal (JS `-=` is always numeric).
        if matches!(op, BinaryOp::Sub) {
            if let IrExprKind::Int(k) = value.kind {
                if (-4_503_599_627_370_495..=4_503_599_627_370_495).contains(&k) {
                    if let Some(cell_y) = match target {
                        IrAssignTarget::CellLocal(id) => Some(self.local_y(*id)?),
                        IrAssignTarget::CellCapture(id) => Some(self.capture_y(*id)?),
                        _ => None,
                    } {
                        self.emit_move(Operand::Y(cell_y), Reg::X(0));
                        self.emit_move(Operand::Int(-k), Reg::X(1));
                        self.emit_call_ext("sunbeam_rt", "cell_pre_incr", 2);
                        return Ok(());
                    }
                }
            }
        }

        let eval_t = self.eval_target(target)?;
        let y_old = self.alloc_temp();
        let y_new = self.alloc_temp();

        self.read_evaluated_target(&eval_t);
        self.emit_move(Operand::X(0), Reg::Y(y_old));

        self.emit_expr(value)?;
        self.emit_move(Operand::X(0), Reg::X(1));
        self.emit_move(Operand::Y(y_old), Reg::X(0));
        self.emit_binary_op_call(op);
        self.emit_move(Operand::X(0), Reg::Y(y_new));

        self.write_evaluated_target(&eval_t, y_new);

        self.free_temp(y_new);
        self.free_temp(y_old);
        self.free_evaluated_target(eval_t);
        Ok(())
    }

    fn emit_logical_assign(
        &mut self,
        op: LogicalOp,
        target: &IrAssignTarget,
        value: &IrExpr,
    ) -> Result<(), CodegenError> {
        let eval_t = self.eval_target(target)?;
        let y_res = self.alloc_temp();
        let done_lbl = self.new_label();

        self.read_evaluated_target(&eval_t);
        self.emit_move(Operand::X(0), Reg::Y(y_res));

        match op {
            LogicalOp::And => {
                self.emit_call_ext("sunbeam_js", "to_bool", 1);
                self.emit(Instruction::IsEqExact {
                    fail: done_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
            }
            LogicalOp::Or => {
                self.emit_call_ext("sunbeam_js", "to_bool", 1);
                self.emit(Instruction::IsNeExact {
                    fail: done_lbl,
                    a: Operand::X(0),
                    b: Operand::atom("true"),
                });
            }
            LogicalOp::NullishCoalesce => {
                self.emit_jump_if_not_nullish(Operand::X(0), done_lbl);
            }
        }

        self.emit_expr(value)?;
        self.emit_move(Operand::X(0), Reg::Y(y_res));
        self.write_evaluated_target(&eval_t, y_res);
        self.emit_move(Operand::X(0), Reg::Y(y_res));
        if !self.terminated {
            self.emit_jump(done_lbl);
        }

        self.emit_label(done_lbl);
        self.emit_move(Operand::Y(y_res), Reg::X(0));
        self.free_temp(y_res);
        self.free_evaluated_target(eval_t);
        Ok(())
    }

    fn emit_update(
        &mut self,
        op: UpdateOp,
        prefix: bool,
        target: &IrAssignTarget,
    ) -> Result<(), CodegenError> {
        let bif = match op {
            UpdateOp::Increment => "+",
            UpdateOp::Decrement => "-",
        };

        // Ultra-fast zero-call path for non-cell local counter (`i++`, `++i`, `i--`, `--i`)!
        if let IrAssignTarget::Local(id) = target {
            let y = self.local_y(*id)?;
            let slow_lbl = self.new_label();
            let done_lbl = self.new_label();

            self.emit_move(Operand::Y(y), Reg::X(0));
            self.emit_guard_safe_add_int(slow_lbl, Operand::X(0));
            if prefix {
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 1,
                    bif: bif.to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::Int(1),
                    dst: Reg::X(0),
                });
                self.emit_move(Operand::X(0), Reg::Y(y));
            } else {
                // Keep old integer in x0, store new integer directly into y!
                self.emit(Instruction::GcBif2 {
                    fail: 0,
                    live: 1,
                    bif: bif.to_string(),
                    arg1: Operand::X(0),
                    arg2: Operand::Int(1),
                    dst: Reg::Y(y),
                });
            }
            self.emit_jump(done_lbl);

            self.emit_label(slow_lbl);
            let y_old = self.alloc_temp();
            self.emit_call_ext("sunbeam_js", "to_number", 1);
            self.emit_move(Operand::X(0), Reg::Y(y_old));
            self.emit_move(Operand::Int(1), Reg::X(1));
            match op {
                UpdateOp::Increment => self.emit_call_ext("sunbeam_js", "add", 2),
                UpdateOp::Decrement => self.emit_call_ext("sunbeam_js", "sub", 2),
            }
            self.emit_move(Operand::X(0), Reg::Y(y));
            if !prefix {
                self.emit_move(Operand::Y(y_old), Reg::X(0));
            }
            self.free_temp(y_old);
            self.emit_label(done_lbl);
            return Ok(());
        }

        // Atomic zero-race path for shared mutable closure cells (`count++`, `++count`, `count--`, `--count`)!
        // Uses `sunbeam_rt:cell_pre_incr/2` / `cell_post_incr/2` (`ets:update_counter`) so concurrent
        // 16-core BEAM HTTP/TCP handlers never lose increments.
        if let Some(cell_y) = match target {
            IrAssignTarget::CellLocal(id) => Some(self.local_y(*id)?),
            IrAssignTarget::CellCapture(id) => Some(self.capture_y(*id)?),
            _ => None,
        } {
            let delta: i64 = match op {
                UpdateOp::Increment => 1,
                UpdateOp::Decrement => -1,
            };
            let rt_fn = if prefix {
                "cell_pre_incr"
            } else {
                "cell_post_incr"
            };
            self.emit_move(Operand::Y(cell_y), Reg::X(0));
            self.emit_move(Operand::Int(delta), Reg::X(1));
            self.emit_call_ext("sunbeam_rt", rt_fn, 2);
            return Ok(());
        }

        let eval_t = self.eval_target(target)?;
        let y_old = self.alloc_temp();
        let y_new = self.alloc_temp();
        let slow_lbl = self.new_label();
        let store_lbl = self.new_label();

        self.read_evaluated_target(&eval_t);
        self.emit_guard_safe_add_int(slow_lbl, Operand::X(0));
        self.emit_move(Operand::X(0), Reg::Y(y_old));
        self.emit(Instruction::GcBif2 {
            fail: 0,
            live: 1,
            bif: bif.to_string(),
            arg1: Operand::X(0),
            arg2: Operand::Int(1),
            dst: Reg::Y(y_new),
        });
        self.emit_jump(store_lbl);

        self.emit_label(slow_lbl);
        self.emit_call_ext("sunbeam_js", "to_number", 1);
        self.emit_move(Operand::X(0), Reg::Y(y_old));
        self.emit_move(Operand::Int(1), Reg::X(1));
        match op {
            UpdateOp::Increment => self.emit_call_ext("sunbeam_js", "add", 2),
            UpdateOp::Decrement => self.emit_call_ext("sunbeam_js", "sub", 2),
        }
        self.emit_move(Operand::X(0), Reg::Y(y_new));

        self.emit_label(store_lbl);
        self.write_evaluated_target(&eval_t, y_new);

        if prefix {
            self.emit_move(Operand::Y(y_new), Reg::X(0));
        } else {
            self.emit_move(Operand::Y(y_old), Reg::X(0));
        }

        self.free_temp(y_new);
        self.free_temp(y_old);
        self.free_evaluated_target(eval_t);
        Ok(())
    }
}
