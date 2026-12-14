//! Static analysis for direct lexical BEAM calls and fixed-arity fast entries (`'__fn_<id>$direct'/N`).
//!
//! Identifies module-local functions whose calling convention does not depend on `this`,
//! `arguments`, `new.target`, or rest parameters, and immutable lexical bindings (`LocalId` /
//! `CaptureId`) that always resolve to a known `FuncId` within the same BEAM module.
//! Such calls compile directly to a native BEAM local `call` instruction, bypassing
//! `sunbeam_rt:call*`, `ArgsList` cons-cell allocation, and closure-wrapper dispatch.

use std::collections::{HashMap, HashSet};

use sunbeam_beam::FuncDecl;
use sunbeam_ir::{
    CaptureSource, FuncId, FunctionKind, IrArrayElem, IrAssignTarget, IrCallArg, IrExpr,
    IrExprKind, IrFunction, IrModule, IrObjProp, IrOptionalOp, IrStmt, IrStmtKind, LocalId,
};

/// Fast direct-entry metadata for a qualifying `IrFunction`.
#[derive(Debug, Clone)]
pub(crate) struct DirectFuncInfo {
    /// Declared `'__fn_<id>$direct'/direct_arity` BEAM function.
    pub decl: FuncDecl,
    /// Whether `This` is passed as `x0` ahead of formal parameters (`direct_this0..3`).
    pub uses_this: bool,
    /// Number of formal parameters (`0..=3`) passed directly in BEAM X registers.
    pub num_params: usize,
    /// Whether `EnvTuple` is passed as the final argument `x(uses_this + num_params)`.
    pub has_env: bool,
    /// Total BEAM arity (`uses_this as u32 + num_params as u32 + has_env as u32`).
    pub direct_arity: u32,
}

impl DirectFuncInfo {
    /// ABI tag atom passed to `sunbeam_rt:make_fn_direct/5`.
    pub(crate) fn tag_atom(&self) -> &'static str {
        match (self.uses_this, self.num_params) {
            (false, 0) => "direct0",
            (false, 1) => "direct1",
            (false, 2) => "direct2",
            (false, 3) => "direct3",
            (true, 0) => "direct_this0",
            (true, 1) => "direct_this1",
            (true, 2) => "direct_this2",
            (true, 3) => "direct_this3",
            _ => unreachable!(),
        }
    }
}

/// A single-definition immutable local variable initialized to `MakeClosure { func_id, captures }`.
#[derive(Debug, Clone)]
pub(crate) struct ImmutableFnBinding {
    pub func_id: FuncId,
    pub captures: Vec<CaptureSource>,
}

/// How `arguments` is accessed within an `IrFunction`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ArgumentsMode {
    /// Function does not reference `arguments`.
    None,
    /// `arguments` never escapes and is only read via `arguments.length` or `arguments[expr]`.
    /// Zero `y_arguments` slot and zero `sunbeam_rt:make_arguments/1` prologue allocation!
    ReadOnly,
    /// `arguments` escapes or is mutated in some branch (e.g. `app.get` cold route branch).
    /// `y_arguments` starts as `undefined` (zero prologue allocation) and materializes lazily
    /// on first escape; unmaterialized `.length`/`[int]` use zero-alloc `erlang:length`/`arg_at`.
    Lazy,
}

/// Module-wide analysis results consumed by `lib.rs`, `func.rs`, and `expr.rs`.
#[derive(Debug, Default)]
pub(crate) struct DirectCallAnalysis {
    /// Qualifying functions that get a fast `'__fn_<id>$direct'/direct_arity` entry.
    pub direct_funcs: HashMap<FuncId, DirectFuncInfo>,
    /// Per-function `arguments` optimization mode (`None` / `ReadOnly` / `Lazy`).
    pub arguments_modes: HashMap<FuncId, ArgumentsMode>,
    /// Qualifying direct functions whose closures can be emitted as pure in-memory
    /// `{ts_fast_fn, Tag, DirectFun, NameBin, JsArity}` tuples (zero `alloc_ref`/pdict/ETS!).
    pub fast_fn_funcs: HashSet<FuncId>,
    /// Single-def immutable non-cell locals in each function: `(owner_fn, local_id) -> binding`.
    pub immutable_locals: HashMap<(FuncId, LocalId), ImmutableFnBinding>,
    /// Parent function map (`child_fn -> parent_fn`) for tracing `CaptureSource::ParentCapture`.
    pub parent_of: HashMap<FuncId, FuncId>,
}

impl DirectCallAnalysis {
    /// Resolve what `CaptureId` in `caller_fn` refers to in its defining ancestor function.
    pub(crate) fn resolve_capture_binding(
        &self,
        module: &IrModule,
        caller_fn: &IrFunction,
        capture_idx: u32,
    ) -> Option<&ImmutableFnBinding> {
        let mut cur_fn = caller_fn;
        let mut cur_cap = cur_fn.captures.get(capture_idx as usize)?;
        let mut visited: HashSet<FuncId> = HashSet::new();
        visited.insert(cur_fn.id);
        loop {
            if cur_cap.is_cell {
                return None;
            }
            let parent_id = *self.parent_of.get(&cur_fn.id)?;
            match cur_cap.source {
                CaptureSource::ParentLocal(lid) => {
                    return self.immutable_locals.get(&(parent_id, lid));
                }
                CaptureSource::ParentCapture(parent_cid) => {
                    if !visited.insert(parent_id) {
                        return None;
                    }
                    cur_fn = module.functions.get(parent_id.0 as usize)?;
                    cur_cap = cur_fn.captures.get(parent_cid.0 as usize)?;
                }
                CaptureSource::ParentThis => return None,
            }
        }
    }
}

/// Analyze `module` to identify qualifying direct-entry functions and immutable lexical function bindings.
pub(crate) fn analyze_module_direct_calls(
    module: &IrModule,
    declare_direct: &mut impl FnMut(&str, u32) -> FuncDecl,
) -> DirectCallAnalysis {
    let mut analysis = DirectCallAnalysis::default();

    // 1. Determine which functions qualify for a fast direct entry `'__fn_<id>$direct'/N`.
    for func in &module.functions {
        if let Some(uses_this) = qualify_for_direct_entry(func) {
            let num_params = func.params.len();
            let has_env = !func.captures.is_empty();
            let direct_arity = u32::from(uses_this) + num_params as u32 + u32::from(has_env);
            let direct_name = format!("{}$direct", func.beam_name);
            let decl = declare_direct(&direct_name, direct_arity);
            analysis.direct_funcs.insert(
                func.id,
                DirectFuncInfo {
                    decl,
                    uses_this,
                    num_params,
                    has_env,
                    direct_arity,
                },
            );
        }
    }

    // 2. Build parent-function map, arguments usage mode, & immutable non-cell MakeClosure locals.
    for func in &module.functions {
        analysis
            .arguments_modes
            .insert(func.id, analyze_arguments_mode(func));
        collect_child_parents(func, &mut analysis.parent_of);
        collect_immutable_fn_locals(func, &mut analysis.immutable_locals);
    }

    // 3. Identify closures eligible for pure in-memory `{ts_fast_fn, Tag, DirectFun, Name, Arity}`.
    collect_fast_fn_funcs(
        module,
        &analysis.direct_funcs,
        &analysis.parent_of,
        &mut analysis.fast_fn_funcs,
    );

    analysis
}

/// Returns `Some(uses_this)` iff `func` can safely be compiled as a fixed-arity direct entry
/// (`'__fn_<id>$direct'`) without `ArgsList`, `arguments`, `new.target`, or rest params.
fn qualify_for_direct_entry(func: &IrFunction) -> Option<bool> {
    if !matches!(func.kind, FunctionKind::Regular | FunctionKind::Arrow) {
        return None;
    }
    if func.uses_arguments {
        return None;
    }
    if func.params.len() > 3 || func.params.iter().any(|p| p.is_rest) {
        return None;
    }
    let (uses_this, uses_new_target) = fn_scan_this_and_new_target(func);
    if uses_new_target {
        return None;
    }
    Some(uses_this)
}

fn fn_scan_this_and_new_target(func: &IrFunction) -> (bool, bool) {
    let mut uses_this = false;
    let mut uses_new_target = false;
    for p in &func.params {
        if let Some(def) = &p.default {
            let (t, nt) = expr_scan_this_and_new_target(def);
            uses_this |= t;
            uses_new_target |= nt;
        }
    }
    let (t, nt) = stmts_scan_this_and_new_target(&func.body);
    (uses_this | t, uses_new_target | nt)
}

fn stmts_scan_this_and_new_target(stmts: &[IrStmt]) -> (bool, bool) {
    let mut uses_this = false;
    let mut uses_new_target = false;
    for s in stmts {
        let (t, nt) = stmt_scan_this_and_new_target(s);
        uses_this |= t;
        uses_new_target |= nt;
        if uses_this && uses_new_target {
            break;
        }
    }
    (uses_this, uses_new_target)
}

fn merge(a: (bool, bool), b: (bool, bool)) -> (bool, bool) {
    (a.0 | b.0, a.1 | b.1)
}

fn stmt_scan_this_and_new_target(stmt: &IrStmt) -> (bool, bool) {
    match &stmt.kind {
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => (false, false),
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => expr_scan_this_and_new_target(e),
        IrStmtKind::Return(opt) | IrStmtKind::VarDecl { init: opt, .. } => opt
            .as_ref()
            .map_or((false, false), expr_scan_this_and_new_target),
        IrStmtKind::Block(s) => stmts_scan_this_and_new_target(s),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => merge(
            expr_scan_this_and_new_target(cond),
            merge(
                stmts_scan_this_and_new_target(then_branch),
                stmts_scan_this_and_new_target(else_branch),
            ),
        ),
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => merge(
            expr_scan_this_and_new_target(cond),
            stmts_scan_this_and_new_target(body),
        ),
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            let mut acc = stmts_scan_this_and_new_target(init);
            if let Some(e) = cond {
                acc = merge(acc, expr_scan_this_and_new_target(e));
            }
            if let Some(e) = update {
                acc = merge(acc, expr_scan_this_and_new_target(e));
            }
            merge(acc, stmts_scan_this_and_new_target(body))
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => merge(
            target_scan_this_and_new_target(target),
            merge(
                expr_scan_this_and_new_target(object),
                stmts_scan_this_and_new_target(body),
            ),
        ),
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => merge(
            target_scan_this_and_new_target(target),
            merge(
                expr_scan_this_and_new_target(iterable),
                stmts_scan_this_and_new_target(body),
            ),
        ),
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            let mut acc = expr_scan_this_and_new_target(discriminant);
            for c in cases {
                if let Some(t) = &c.test {
                    acc = merge(acc, expr_scan_this_and_new_target(t));
                }
                acc = merge(acc, stmts_scan_this_and_new_target(&c.consequent));
            }
            acc
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            let mut acc = stmts_scan_this_and_new_target(body);
            if let Some(c) = catch {
                acc = merge(acc, stmts_scan_this_and_new_target(&c.body));
            }
            if let Some(f) = finally {
                acc = merge(acc, stmts_scan_this_and_new_target(f));
            }
            acc
        }
        IrStmtKind::Labeled { body, .. } => stmt_scan_this_and_new_target(body),
    }
}

fn target_scan_this_and_new_target(t: &IrAssignTarget) -> (bool, bool) {
    match t {
        IrAssignTarget::Member { object, property } => merge(
            expr_scan_this_and_new_target(object),
            expr_scan_this_and_new_target(property),
        ),
        IrAssignTarget::PrivateMember { object, .. } => expr_scan_this_and_new_target(object),
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => merge(
            (true, false),
            merge(
                expr_scan_this_and_new_target(super_class),
                expr_scan_this_and_new_target(property),
            ),
        ),
        IrAssignTarget::Local(_)
        | IrAssignTarget::CellLocal(_)
        | IrAssignTarget::Capture(_)
        | IrAssignTarget::CellCapture(_)
        | IrAssignTarget::Global(_)
        | IrAssignTarget::Discard => (false, false),
    }
}

fn expr_scan_this_and_new_target(expr: &IrExpr) -> (bool, bool) {
    match &expr.kind {
        IrExprKind::This => (true, false),
        IrExprKind::NewTarget => (false, true),
        IrExprKind::SuperMember {
            super_class,
            property,
        } => merge(
            (true, false),
            merge(
                expr_scan_this_and_new_target(super_class),
                expr_scan_this_and_new_target(property),
            ),
        ),
        IrExprKind::SuperCall { super_class, args } => merge(
            (true, false),
            merge(
                expr_scan_this_and_new_target(super_class),
                call_args_scan(args),
            ),
        ),
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => merge(
            (true, false),
            merge(
                expr_scan_this_and_new_target(super_class),
                merge(expr_scan_this_and_new_target(property), call_args_scan(args)),
            ),
        ),
        IrExprKind::MakeClosure { captures, .. } => (
            captures.iter().any(|c| matches!(c, CaptureSource::ParentThis)),
            false,
        ),
        IrExprKind::Class {
            super_class,
            ctor_captures,
            members,
            static_init_captures,
            ..
        } => {
            let mut acc = (
                ctor_captures
                    .iter()
                    .any(|c| matches!(c, CaptureSource::ParentThis))
                    || static_init_captures
                        .iter()
                        .any(|c| matches!(c, CaptureSource::ParentThis)),
                false,
            );
            if let Some(sc) = super_class {
                acc = merge(acc, expr_scan_this_and_new_target(sc));
            }
            for m in members {
                acc = merge(acc, expr_scan_this_and_new_target(&m.key));
                acc = merge(acc, expr_scan_this_and_new_target(&m.func));
            }
            acc
        }
        IrExprKind::Array(elems) => elems.iter().fold((false, false), |acc, el| match el {
            IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => {
                merge(acc, expr_scan_this_and_new_target(e))
            }
            IrArrayElem::Hole => acc,
        }),
        IrExprKind::Object(props) => props.iter().fold((false, false), |acc, p| match p {
            IrObjProp::KeyValue { key, value } => merge(
                acc,
                merge(
                    expr_scan_this_and_new_target(key),
                    expr_scan_this_and_new_target(value),
                ),
            ),
            IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => merge(
                acc,
                merge(
                    expr_scan_this_and_new_target(key),
                    expr_scan_this_and_new_target(func),
                ),
            ),
            IrObjProp::Spread(e) => merge(acc, expr_scan_this_and_new_target(e)),
        }),
        IrExprKind::TemplateLiteral { exprs, .. } => exprs
            .iter()
            .fold((false, false), |acc, e| merge(acc, expr_scan_this_and_new_target(e))),
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            let mut acc = expr_scan_this_and_new_target(tag);
            if let Some(t) = this_expr {
                acc = merge(acc, expr_scan_this_and_new_target(t));
            }
            for e in exprs {
                acc = merge(acc, expr_scan_this_and_new_target(e));
            }
            acc
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => merge(
            expr_scan_this_and_new_target(object),
            expr_scan_this_and_new_target(property),
        ),
        IrExprKind::PrivateMember { object, .. } => expr_scan_this_and_new_target(object),
        IrExprKind::InitPrivate { object, value, .. } => merge(
            expr_scan_this_and_new_target(object),
            expr_scan_this_and_new_target(value),
        ),
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            merge(expr_scan_this_and_new_target(callee), call_args_scan(args))
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => merge(
            expr_scan_this_and_new_target(object),
            merge(expr_scan_this_and_new_target(property), call_args_scan(args)),
        ),
        IrExprKind::OptionalChain { base, chain } => {
            let mut acc = expr_scan_this_and_new_target(base);
            for step in chain {
                match step {
                    IrOptionalOp::Member { property, .. } => {
                        acc = merge(acc, expr_scan_this_and_new_target(property));
                    }
                    IrOptionalOp::Call { args, .. } => {
                        acc = merge(acc, call_args_scan(args));
                    }
                }
            }
            acc
        }
        IrExprKind::Unary { operand, .. }
        | IrExprKind::Await(operand)
        | IrExprKind::DynamicImport(operand)
        | IrExprKind::Require(operand)
        | IrExprKind::RequireResolve(operand)
        | IrExprKind::ArrayRest {
            iterable: operand, ..
        } => expr_scan_this_and_new_target(operand),
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => merge(
            expr_scan_this_and_new_target(left),
            expr_scan_this_and_new_target(right),
        ),
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => merge(
            expr_scan_this_and_new_target(cond),
            merge(
                expr_scan_this_and_new_target(consequent),
                expr_scan_this_and_new_target(alternate),
            ),
        ),
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => merge(
            target_scan_this_and_new_target(target),
            expr_scan_this_and_new_target(value),
        ),
        IrExprKind::Update { target, .. } => target_scan_this_and_new_target(target),
        IrExprKind::Sequence(exprs) => exprs
            .iter()
            .fold((false, false), |acc, e| merge(acc, expr_scan_this_and_new_target(e))),
        IrExprKind::Yield { value, .. } => value
            .as_deref()
            .map_or((false, false), expr_scan_this_and_new_target),
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            let mut acc = expr_scan_this_and_new_target(source);
            for k in excluded_keys {
                acc = merge(acc, expr_scan_this_and_new_target(k));
            }
            acc
        }
        IrExprKind::BlockExpr { stmts, result } => merge(
            stmts_scan_this_and_new_target(stmts),
            expr_scan_this_and_new_target(result),
        ),
        _ => (false, false),
    }
}

fn call_args_scan(args: &[IrCallArg]) -> (bool, bool) {
    args.iter().fold((false, false), |acc, a| match a {
        IrCallArg::Expr(e) | IrCallArg::Spread(e) => merge(acc, expr_scan_this_and_new_target(e)),
    })
}

/// Record direct parent-child function relationships (`child_fn -> parent_fn`).
fn collect_child_parents(parent: &IrFunction, parent_of: &mut HashMap<FuncId, FuncId>) {
    for p in &parent.params {
        if let Some(def) = &p.default {
            walk_expr_children(def, parent.id, parent_of);
        }
    }
    walk_stmts_children(&parent.body, parent.id, parent_of);
}

fn walk_stmts_children(stmts: &[IrStmt], parent_id: FuncId, parent_of: &mut HashMap<FuncId, FuncId>) {
    for s in stmts {
        walk_stmt_children(s, parent_id, parent_of);
    }
}

fn walk_stmt_children(stmt: &IrStmt, parent_id: FuncId, parent_of: &mut HashMap<FuncId, FuncId>) {
    match &stmt.kind {
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => {}
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => walk_expr_children(e, parent_id, parent_of),
        IrStmtKind::Return(opt) | IrStmtKind::VarDecl { init: opt, .. } => {
            if let Some(e) = opt {
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrStmtKind::Block(s) => walk_stmts_children(s, parent_id, parent_of),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            walk_expr_children(cond, parent_id, parent_of);
            walk_stmts_children(then_branch, parent_id, parent_of);
            walk_stmts_children(else_branch, parent_id, parent_of);
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            walk_expr_children(cond, parent_id, parent_of);
            walk_stmts_children(body, parent_id, parent_of);
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            walk_stmts_children(init, parent_id, parent_of);
            if let Some(e) = cond {
                walk_expr_children(e, parent_id, parent_of);
            }
            if let Some(e) = update {
                walk_expr_children(e, parent_id, parent_of);
            }
            walk_stmts_children(body, parent_id, parent_of);
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            walk_target_children(target, parent_id, parent_of);
            walk_expr_children(object, parent_id, parent_of);
            walk_stmts_children(body, parent_id, parent_of);
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            walk_target_children(target, parent_id, parent_of);
            walk_expr_children(iterable, parent_id, parent_of);
            walk_stmts_children(body, parent_id, parent_of);
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            walk_expr_children(discriminant, parent_id, parent_of);
            for c in cases {
                if let Some(t) = &c.test {
                    walk_expr_children(t, parent_id, parent_of);
                }
                walk_stmts_children(&c.consequent, parent_id, parent_of);
            }
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            walk_stmts_children(body, parent_id, parent_of);
            if let Some(c) = catch {
                walk_stmts_children(&c.body, parent_id, parent_of);
            }
            if let Some(f) = finally {
                walk_stmts_children(f, parent_id, parent_of);
            }
        }
        IrStmtKind::Labeled { body, .. } => walk_stmt_children(body, parent_id, parent_of),
    }
}

fn walk_target_children(
    t: &IrAssignTarget,
    parent_id: FuncId,
    parent_of: &mut HashMap<FuncId, FuncId>,
) {
    match t {
        IrAssignTarget::Member { object, property } => {
            walk_expr_children(object, parent_id, parent_of);
            walk_expr_children(property, parent_id, parent_of);
        }
        IrAssignTarget::PrivateMember { object, .. } => {
            walk_expr_children(object, parent_id, parent_of);
        }
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => {
            walk_expr_children(super_class, parent_id, parent_of);
            walk_expr_children(property, parent_id, parent_of);
        }
        _ => {}
    }
}

fn walk_expr_children(expr: &IrExpr, parent_id: FuncId, parent_of: &mut HashMap<FuncId, FuncId>) {
    match &expr.kind {
        IrExprKind::MakeClosure { func_id, .. } => {
            if *func_id != parent_id {
                parent_of.insert(*func_id, parent_id);
            }
        }
        IrExprKind::Class {
            super_class,
            ctor,
            members,
            static_init,
            ..
        } => {
            parent_of.insert(*ctor, parent_id);
            if let Some(si) = static_init {
                parent_of.insert(*si, parent_id);
            }
            if let Some(sc) = super_class {
                walk_expr_children(sc, parent_id, parent_of);
            }
            for m in members {
                walk_expr_children(&m.key, parent_id, parent_of);
                walk_expr_children(&m.func, parent_id, parent_of);
            }
        }
        IrExprKind::Array(elems) => {
            for el in elems {
                if let IrArrayElem::Expr(e) | IrArrayElem::Spread(e) = el {
                    walk_expr_children(e, parent_id, parent_of);
                }
            }
        }
        IrExprKind::Object(props) => {
            for p in props {
                match p {
                    IrObjProp::KeyValue { key, value } => {
                        walk_expr_children(key, parent_id, parent_of);
                        walk_expr_children(value, parent_id, parent_of);
                    }
                    IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                        walk_expr_children(key, parent_id, parent_of);
                        walk_expr_children(func, parent_id, parent_of);
                    }
                    IrObjProp::Spread(e) => walk_expr_children(e, parent_id, parent_of),
                }
            }
        }
        IrExprKind::TemplateLiteral { exprs, .. } => {
            for e in exprs {
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            walk_expr_children(tag, parent_id, parent_of);
            if let Some(t) = this_expr {
                walk_expr_children(t, parent_id, parent_of);
            }
            for e in exprs {
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => {
            walk_expr_children(object, parent_id, parent_of);
            walk_expr_children(property, parent_id, parent_of);
        }
        IrExprKind::PrivateMember { object, .. } => {
            walk_expr_children(object, parent_id, parent_of);
        }
        IrExprKind::InitPrivate { object, value, .. } => {
            walk_expr_children(object, parent_id, parent_of);
            walk_expr_children(value, parent_id, parent_of);
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => {
            walk_expr_children(super_class, parent_id, parent_of);
            walk_expr_children(property, parent_id, parent_of);
        }
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            walk_expr_children(callee, parent_id, parent_of);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                walk_expr_children(e, parent_id, parent_of);
            }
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
            walk_expr_children(object, parent_id, parent_of);
            walk_expr_children(property, parent_id, parent_of);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrExprKind::SuperCall { super_class, args } => {
            walk_expr_children(super_class, parent_id, parent_of);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrExprKind::OptionalChain { base, chain } => {
            walk_expr_children(base, parent_id, parent_of);
            for step in chain {
                match step {
                    IrOptionalOp::Member { property, .. } => {
                        walk_expr_children(property, parent_id, parent_of);
                    }
                    IrOptionalOp::Call { args, .. } => {
                        for a in args {
                            let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                            walk_expr_children(e, parent_id, parent_of);
                        }
                    }
                }
            }
        }
        IrExprKind::Unary { operand, .. }
        | IrExprKind::Await(operand)
        | IrExprKind::DynamicImport(operand)
        | IrExprKind::Require(operand)
        | IrExprKind::RequireResolve(operand)
        | IrExprKind::ArrayRest {
            iterable: operand, ..
        } => walk_expr_children(operand, parent_id, parent_of),
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            walk_expr_children(left, parent_id, parent_of);
            walk_expr_children(right, parent_id, parent_of);
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            walk_expr_children(cond, parent_id, parent_of);
            walk_expr_children(consequent, parent_id, parent_of);
            walk_expr_children(alternate, parent_id, parent_of);
        }
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            walk_target_children(target, parent_id, parent_of);
            walk_expr_children(value, parent_id, parent_of);
        }
        IrExprKind::Update { target, .. } => walk_target_children(target, parent_id, parent_of),
        IrExprKind::Sequence(exprs) => {
            for e in exprs {
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrExprKind::Yield { value, .. } => {
            if let Some(e) = value {
                walk_expr_children(e, parent_id, parent_of);
            }
        }
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            walk_expr_children(source, parent_id, parent_of);
            for k in excluded_keys {
                walk_expr_children(k, parent_id, parent_of);
            }
        }
        IrExprKind::BlockExpr { stmts, result } => {
            walk_stmts_children(stmts, parent_id, parent_of);
            walk_expr_children(result, parent_id, parent_of);
        }
        _ => {}
    }
}

/// Find every non-cell, non-parameter local in `func` that is written ONCE via
/// `VarDecl { local, init: Some(MakeClosure { func_id, captures }), is_cell: false }`
/// and never reassigned anywhere in `func`.
fn collect_immutable_fn_locals(
    func: &IrFunction,
    out: &mut HashMap<(FuncId, LocalId), ImmutableFnBinding>,
) {
    let mut write_counts: HashMap<LocalId, usize> = HashMap::new();
    let mut closure_defs: HashMap<LocalId, ImmutableFnBinding> = HashMap::new();
    let mut disqualified: HashSet<LocalId> = HashSet::new();

    for local in &func.locals {
        if local.is_cell {
            disqualified.insert(local.id);
        }
    }
    for param in &func.params {
        disqualified.insert(param.local);
        if let Some(def) = &param.default {
            count_expr_writes(def, &mut write_counts, &mut disqualified);
        }
    }

    count_stmts_writes(&func.body, &mut write_counts, &mut closure_defs, &mut disqualified);

    for (lid, binding) in closure_defs {
        if !disqualified.contains(&lid) && write_counts.get(&lid).copied() == Some(1) {
            out.insert((func.id, lid), binding);
        }
    }
}

fn count_stmts_writes(
    stmts: &[IrStmt],
    writes: &mut HashMap<LocalId, usize>,
    defs: &mut HashMap<LocalId, ImmutableFnBinding>,
    disqualified: &mut HashSet<LocalId>,
) {
    for stmt in stmts {
        count_stmt_writes(stmt, writes, defs, disqualified);
    }
}

fn count_stmt_writes(
    stmt: &IrStmt,
    writes: &mut HashMap<LocalId, usize>,
    defs: &mut HashMap<LocalId, ImmutableFnBinding>,
    disqualified: &mut HashSet<LocalId>,
) {
    match &stmt.kind {
        IrStmtKind::VarDecl {
            local,
            init,
            is_cell,
        } => {
            if *is_cell {
                disqualified.insert(*local);
            }
            *writes.entry(*local).or_insert(0) += 1;
            if let Some(e) = init {
                if let IrExprKind::MakeClosure { func_id, captures } = &e.kind {
                    defs.insert(
                        *local,
                        ImmutableFnBinding {
                            func_id: *func_id,
                            captures: captures.clone(),
                        },
                    );
                } else {
                    disqualified.insert(*local);
                }
                count_expr_writes(e, writes, disqualified);
            } else {
                disqualified.insert(*local);
            }
        }
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => count_expr_writes(e, writes, disqualified),
        IrStmtKind::Return(opt) => {
            if let Some(e) = opt {
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrStmtKind::Block(s) => count_stmts_writes(s, writes, defs, disqualified),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            count_expr_writes(cond, writes, disqualified);
            count_stmts_writes(then_branch, writes, defs, disqualified);
            count_stmts_writes(else_branch, writes, defs, disqualified);
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            count_expr_writes(cond, writes, disqualified);
            count_stmts_writes(body, writes, defs, disqualified);
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            count_stmts_writes(init, writes, defs, disqualified);
            if let Some(e) = cond {
                count_expr_writes(e, writes, disqualified);
            }
            if let Some(e) = update {
                count_expr_writes(e, writes, disqualified);
            }
            count_stmts_writes(body, writes, defs, disqualified);
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            mark_target_write(target, writes, disqualified);
            count_expr_writes(object, writes, disqualified);
            count_stmts_writes(body, writes, defs, disqualified);
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            mark_target_write(target, writes, disqualified);
            count_expr_writes(iterable, writes, disqualified);
            count_stmts_writes(body, writes, defs, disqualified);
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            count_expr_writes(discriminant, writes, disqualified);
            for c in cases {
                if let Some(t) = &c.test {
                    count_expr_writes(t, writes, disqualified);
                }
                count_stmts_writes(&c.consequent, writes, defs, disqualified);
            }
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            count_stmts_writes(body, writes, defs, disqualified);
            if let Some(c) = catch {
                if let Some(b) = c.binding {
                    disqualified.insert(b);
                }
                count_stmts_writes(&c.body, writes, defs, disqualified);
            }
            if let Some(f) = finally {
                count_stmts_writes(f, writes, defs, disqualified);
            }
        }
        IrStmtKind::Labeled { body, .. } => count_stmt_writes(body, writes, defs, disqualified),
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => {}
    }
}

fn mark_target_write(
    t: &IrAssignTarget,
    writes: &mut HashMap<LocalId, usize>,
    disqualified: &mut HashSet<LocalId>,
) {
    match t {
        IrAssignTarget::Local(lid) | IrAssignTarget::CellLocal(lid) => {
            *writes.entry(*lid).or_insert(0) += 1;
            disqualified.insert(*lid);
        }
        IrAssignTarget::Member { object, property } => {
            count_expr_writes(object, writes, disqualified);
            count_expr_writes(property, writes, disqualified);
        }
        IrAssignTarget::PrivateMember { object, .. } => {
            count_expr_writes(object, writes, disqualified);
        }
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => {
            count_expr_writes(super_class, writes, disqualified);
            count_expr_writes(property, writes, disqualified);
        }
        _ => {}
    }
}

fn count_expr_writes(
    expr: &IrExpr,
    writes: &mut HashMap<LocalId, usize>,
    disqualified: &mut HashSet<LocalId>,
) {
    match &expr.kind {
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            mark_target_write(target, writes, disqualified);
            count_expr_writes(value, writes, disqualified);
        }
        IrExprKind::Update { target, .. } => mark_target_write(target, writes, disqualified),
        IrExprKind::Array(elems) => {
            for el in elems {
                if let IrArrayElem::Expr(e) | IrArrayElem::Spread(e) = el {
                    count_expr_writes(e, writes, disqualified);
                }
            }
        }
        IrExprKind::Object(props) => {
            for p in props {
                match p {
                    IrObjProp::KeyValue { key, value } => {
                        count_expr_writes(key, writes, disqualified);
                        count_expr_writes(value, writes, disqualified);
                    }
                    IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                        count_expr_writes(key, writes, disqualified);
                        count_expr_writes(func, writes, disqualified);
                    }
                    IrObjProp::Spread(e) => count_expr_writes(e, writes, disqualified),
                }
            }
        }
        IrExprKind::TemplateLiteral { exprs, .. } => {
            for e in exprs {
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            count_expr_writes(tag, writes, disqualified);
            if let Some(t) = this_expr {
                count_expr_writes(t, writes, disqualified);
            }
            for e in exprs {
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => {
            count_expr_writes(object, writes, disqualified);
            count_expr_writes(property, writes, disqualified);
        }
        IrExprKind::PrivateMember { object, .. } => count_expr_writes(object, writes, disqualified),
        IrExprKind::InitPrivate { object, value, .. } => {
            count_expr_writes(object, writes, disqualified);
            count_expr_writes(value, writes, disqualified);
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => {
            count_expr_writes(super_class, writes, disqualified);
            count_expr_writes(property, writes, disqualified);
        }
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            count_expr_writes(callee, writes, disqualified);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                count_expr_writes(e, writes, disqualified);
            }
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
            count_expr_writes(object, writes, disqualified);
            count_expr_writes(property, writes, disqualified);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrExprKind::SuperCall { super_class, args } => {
            count_expr_writes(super_class, writes, disqualified);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrExprKind::OptionalChain { base, chain } => {
            count_expr_writes(base, writes, disqualified);
            for step in chain {
                match step {
                    IrOptionalOp::Member { property, .. } => {
                        count_expr_writes(property, writes, disqualified);
                    }
                    IrOptionalOp::Call { args, .. } => {
                        for a in args {
                            let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                            count_expr_writes(e, writes, disqualified);
                        }
                    }
                }
            }
        }
        IrExprKind::Unary { operand, .. }
        | IrExprKind::Await(operand)
        | IrExprKind::DynamicImport(operand)
        | IrExprKind::Require(operand)
        | IrExprKind::RequireResolve(operand)
        | IrExprKind::ArrayRest {
            iterable: operand, ..
        } => count_expr_writes(operand, writes, disqualified),
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            count_expr_writes(left, writes, disqualified);
            count_expr_writes(right, writes, disqualified);
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            count_expr_writes(cond, writes, disqualified);
            count_expr_writes(consequent, writes, disqualified);
            count_expr_writes(alternate, writes, disqualified);
        }
        IrExprKind::Sequence(exprs) => {
            for e in exprs {
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrExprKind::Yield { value, .. } => {
            if let Some(e) = value {
                count_expr_writes(e, writes, disqualified);
            }
        }
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            count_expr_writes(source, writes, disqualified);
            for k in excluded_keys {
                count_expr_writes(k, writes, disqualified);
            }
        }
        IrExprKind::Class {
            super_class,
            members,
            ..
        } => {
            if let Some(sc) = super_class {
                count_expr_writes(sc, writes, disqualified);
            }
            for m in members {
                count_expr_writes(&m.key, writes, disqualified);
                count_expr_writes(&m.func, writes, disqualified);
            }
        }
        IrExprKind::BlockExpr { stmts, result } => {
            let mut dummy_defs = HashMap::new();
            count_stmts_writes(stmts, writes, &mut dummy_defs, disqualified);
            count_expr_writes(result, writes, disqualified);
        }
        _ => {}
    }
}

/// Analyze how `func` uses `IrExprKind::Arguments` to determine whether `make_arguments/1`
/// can be eliminated (`ReadOnly`) or deferred until first escaping branch (`Lazy`).
fn analyze_arguments_mode(func: &IrFunction) -> ArgumentsMode {
    if !func.uses_arguments {
        return ArgumentsMode::None;
    }
    let mut escapes = false;
    for p in &func.params {
        if let Some(def) = &p.default {
            scan_expr_arguments_escape(def, &mut escapes);
        }
    }
    scan_stmts_arguments_escape(&func.body, &mut escapes);
    if escapes {
        ArgumentsMode::Lazy
    } else {
        ArgumentsMode::ReadOnly
    }
}

fn scan_stmts_arguments_escape(stmts: &[IrStmt], escapes: &mut bool) {
    for stmt in stmts {
        if *escapes {
            return;
        }
        scan_stmt_arguments_escape(stmt, escapes);
    }
}

fn scan_stmt_arguments_escape(stmt: &IrStmt, escapes: &mut bool) {
    if *escapes {
        return;
    }
    match &stmt.kind {
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => {}
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => scan_expr_arguments_escape(e, escapes),
        IrStmtKind::Return(opt) | IrStmtKind::VarDecl { init: opt, .. } => {
            if let Some(e) = opt {
                scan_expr_arguments_escape(e, escapes);
            }
        }
        IrStmtKind::Block(s) => scan_stmts_arguments_escape(s, escapes),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            scan_expr_arguments_escape(cond, escapes);
            scan_stmts_arguments_escape(then_branch, escapes);
            scan_stmts_arguments_escape(else_branch, escapes);
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            scan_expr_arguments_escape(cond, escapes);
            scan_stmts_arguments_escape(body, escapes);
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            scan_stmts_arguments_escape(init, escapes);
            if let Some(e) = cond {
                scan_expr_arguments_escape(e, escapes);
            }
            if let Some(e) = update {
                scan_expr_arguments_escape(e, escapes);
            }
            scan_stmts_arguments_escape(body, escapes);
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            scan_target_arguments_escape(target, escapes);
            scan_expr_arguments_escape(object, escapes);
            scan_stmts_arguments_escape(body, escapes);
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            scan_target_arguments_escape(target, escapes);
            scan_expr_arguments_escape(iterable, escapes);
            scan_stmts_arguments_escape(body, escapes);
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            scan_expr_arguments_escape(discriminant, escapes);
            for c in cases {
                if let Some(t) = &c.test {
                    scan_expr_arguments_escape(t, escapes);
                }
                scan_stmts_arguments_escape(&c.consequent, escapes);
            }
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            scan_stmts_arguments_escape(body, escapes);
            if let Some(c) = catch {
                scan_stmts_arguments_escape(&c.body, escapes);
            }
            if let Some(f) = finally {
                scan_stmts_arguments_escape(f, escapes);
            }
        }
        IrStmtKind::Labeled { body, .. } => scan_stmt_arguments_escape(body, escapes),
    }
}

fn scan_target_arguments_escape(target: &IrAssignTarget, escapes: &mut bool) {
    match target {
        IrAssignTarget::Member { object, property } => {
            // Assigning to `arguments[i] = ...` or `arguments.length = ...` mutates `arguments`!
            scan_expr_arguments_escape(object, escapes);
            scan_expr_arguments_escape(property, escapes);
        }
        IrAssignTarget::PrivateMember { object, .. } => {
            scan_expr_arguments_escape(object, escapes);
        }
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => {
            scan_expr_arguments_escape(super_class, escapes);
            scan_expr_arguments_escape(property, escapes);
        }
        _ => {}
    }
}

fn scan_expr_arguments_escape(expr: &IrExpr, escapes: &mut bool) {
    if *escapes {
        return;
    }
    match &expr.kind {
        // Any non-read-Member occurrence of `arguments` escapes or mutates it!
        IrExprKind::Arguments => {
            *escapes = true;
        }
        // Read-only `arguments.length` or `arguments[expr]` does NOT escape `arguments`!
        IrExprKind::Member { object, property } => {
            if !matches!(object.kind, IrExprKind::Arguments) {
                scan_expr_arguments_escape(object, escapes);
            }
            scan_expr_arguments_escape(property, escapes);
        }
        IrExprKind::Delete { object, property } => {
            scan_expr_arguments_escape(object, escapes);
            scan_expr_arguments_escape(property, escapes);
        }
        IrExprKind::PrivateMember { object, .. } => {
            scan_expr_arguments_escape(object, escapes);
        }
        IrExprKind::InitPrivate { object, value, .. } => {
            scan_expr_arguments_escape(object, escapes);
            scan_expr_arguments_escape(value, escapes);
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => {
            scan_expr_arguments_escape(super_class, escapes);
            scan_expr_arguments_escape(property, escapes);
        }
        IrExprKind::SuperCall { super_class, args } => {
            scan_expr_arguments_escape(super_class, escapes);
            scan_call_args_arguments_escape(args, escapes);
        }
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => {
            scan_expr_arguments_escape(super_class, escapes);
            scan_expr_arguments_escape(property, escapes);
            scan_call_args_arguments_escape(args, escapes);
        }
        IrExprKind::Class {
            super_class,
            members,
            ..
        } => {
            if let Some(sc) = super_class {
                scan_expr_arguments_escape(sc, escapes);
            }
            for m in members {
                scan_expr_arguments_escape(&m.key, escapes);
                scan_expr_arguments_escape(&m.func, escapes);
            }
        }
        IrExprKind::Array(elems) => {
            for el in elems {
                if let IrArrayElem::Expr(e) | IrArrayElem::Spread(e) = el {
                    scan_expr_arguments_escape(e, escapes);
                }
            }
        }
        IrExprKind::Object(props) => {
            for p in props {
                match p {
                    IrObjProp::KeyValue { key, value } => {
                        scan_expr_arguments_escape(key, escapes);
                        scan_expr_arguments_escape(value, escapes);
                    }
                    IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                        scan_expr_arguments_escape(key, escapes);
                        scan_expr_arguments_escape(func, escapes);
                    }
                    IrObjProp::Spread(e) => scan_expr_arguments_escape(e, escapes),
                }
            }
        }
        IrExprKind::TemplateLiteral { exprs, .. } => {
            for e in exprs {
                scan_expr_arguments_escape(e, escapes);
            }
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            scan_expr_arguments_escape(tag, escapes);
            if let Some(t) = this_expr {
                scan_expr_arguments_escape(t, escapes);
            }
            for e in exprs {
                scan_expr_arguments_escape(e, escapes);
            }
        }
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            scan_expr_arguments_escape(callee, escapes);
            scan_call_args_arguments_escape(args, escapes);
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            // Note: `arguments[0]()` binds `this = arguments`, so `object` escapes!
            scan_expr_arguments_escape(object, escapes);
            scan_expr_arguments_escape(property, escapes);
            scan_call_args_arguments_escape(args, escapes);
        }
        IrExprKind::OptionalChain { base, chain } => {
            scan_expr_arguments_escape(base, escapes);
            for step in chain {
                match step {
                    IrOptionalOp::Member { property, .. } => {
                        scan_expr_arguments_escape(property, escapes);
                    }
                    IrOptionalOp::Call { args, .. } => {
                        scan_call_args_arguments_escape(args, escapes);
                    }
                }
            }
        }
        IrExprKind::Unary { operand, .. }
        | IrExprKind::Await(operand)
        | IrExprKind::DynamicImport(operand)
        | IrExprKind::Require(operand)
        | IrExprKind::RequireResolve(operand)
        | IrExprKind::ArrayRest {
            iterable: operand, ..
        } => scan_expr_arguments_escape(operand, escapes),
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            scan_expr_arguments_escape(left, escapes);
            scan_expr_arguments_escape(right, escapes);
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            scan_expr_arguments_escape(cond, escapes);
            scan_expr_arguments_escape(consequent, escapes);
            scan_expr_arguments_escape(alternate, escapes);
        }
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            scan_target_arguments_escape(target, escapes);
            scan_expr_arguments_escape(value, escapes);
        }
        IrExprKind::Update { target, .. } => scan_target_arguments_escape(target, escapes),
        IrExprKind::Sequence(exprs) => {
            for e in exprs {
                scan_expr_arguments_escape(e, escapes);
            }
        }
        IrExprKind::Yield { value, .. } => {
            if let Some(e) = value {
                scan_expr_arguments_escape(e, escapes);
            }
        }
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            scan_expr_arguments_escape(source, escapes);
            for k in excluded_keys {
                scan_expr_arguments_escape(k, escapes);
            }
        }
        IrExprKind::BlockExpr { stmts, result } => {
            scan_stmts_arguments_escape(stmts, escapes);
            scan_expr_arguments_escape(result, escapes);
        }
        _ => {}
    }
}

fn scan_call_args_arguments_escape(args: &[IrCallArg], escapes: &mut bool) {
    for a in args {
        match a {
            IrCallArg::Expr(e) | IrCallArg::Spread(e) => scan_expr_arguments_escape(e, escapes),
        }
    }
}

// ============================================================================
// Wave 17: Pure In-Memory Zero-Ref Closures `{ts_fast_fn, Tag, DirectFun, Name, Arity}`
// ============================================================================

fn qualifies_as_fast_fn_target(
    module: &IrModule,
    direct_funcs: &HashMap<FuncId, DirectFuncInfo>,
    parent_of: &HashMap<FuncId, FuncId>,
    enclosing_fn_id: FuncId,
    func_id: FuncId,
) -> bool {
    // Ignore named function expression self-bindings (`func_id == enclosing_fn_id`), and
    // NEVER convert closures whose defining parent is `ModuleInit` (e.g. `module.exports = fn`).
    if func_id == enclosing_fn_id || parent_of.get(&func_id).copied() == Some(module.init_fn) {
        return false;
    }
    let Some(dinfo) = direct_funcs.get(&func_id) else {
        return false;
    };
    let Some(target_fn) = module.functions.get(func_id.0 as usize) else {
        return false;
    };
    match target_fn.kind {
        // Arrows are never constructors and have no `.prototype`.
        FunctionKind::Arrow => true,
        // Non-`this` Regular functions (e.g. Express `next`, `param`, `processParams` callback)
        // cannot initialize `this` in `new`, and are verified non-constructed/non-mutated below.
        FunctionKind::Regular => !dinfo.uses_this,
        _ => false,
    }
}

fn is_unsafe_fast_fn_method(name: &str) -> bool {
    matches!(
        name,
        "__name"
            | "defineProperty"
            | "defineProperties"
            | "setPrototypeOf"
            | "getOwnPropertyDescriptor"
            | "getOwnPropertyDescriptors"
            | "getOwnPropertyNames"
            | "getOwnPropertySymbols"
            | "assign"
            | "create"
            | "freeze"
            | "seal"
            | "preventExtensions"
            | "is"
            | "add"
            | "has"
            | "set"
            | "get"
            | "delete"
            | "push"
            | "unshift"
            | "concat"
            | "splice"
            | "off"
            | "removeListener"
            | "strictEqual"
            | "notStrictEqual"
            | "equal"
            | "notEqual"
            | "deepStrictEqual"
            | "deepEqual"
            | "ok"
            | "throws"
            | "doesNotThrow"
            | "rejects"
            | "doesNotReject"
    )
}

fn is_unsafe_fast_fn_callee(callee: &IrExpr, func: &IrFunction) -> bool {
    match &callee.kind {
        IrExprKind::Global(name) => is_unsafe_fast_fn_method(name) || name == "assert" || name == "expect",
        IrExprKind::Local(lid) | IrExprKind::CellLocal(lid) => func
            .locals
            .get(lid.0 as usize)
            .is_some_and(|l| is_unsafe_fast_fn_method(&l.name) || l.name == "assert" || l.name == "expect"),
        IrExprKind::Capture(cid) | IrExprKind::CellCapture(cid) => func
            .captures
            .get(cid.0 as usize)
            .is_some_and(|c| is_unsafe_fast_fn_method(&c.name) || c.name == "assert" || c.name == "expect"),
        IrExprKind::Member { property, .. } => {
            matches!(&property.kind, IrExprKind::String(s) if is_unsafe_fast_fn_method(s))
        }
        _ => false,
    }
}

fn collect_fast_fn_funcs(
    module: &IrModule,
    direct_funcs: &HashMap<FuncId, DirectFuncInfo>,
    parent_of: &HashMap<FuncId, FuncId>,
    out: &mut HashSet<FuncId>,
) {
    // Build children adjacency list (`parent -> Vec<child>`) for capture-use propagation.
    let mut children_of: HashMap<FuncId, Vec<FuncId>> = HashMap::new();
    for (&child, &parent) in parent_of {
        children_of.entry(parent).or_default().push(child);
    }

    for func in &module.functions {
        // Keep top-level module functions as full `{ts_fn, Ref}` (allocated once at startup!).
        if func.kind == FunctionKind::ModuleInit {
            continue;
        }

        // Pattern 1: Inline anonymous callbacks passed directly as Call / MethodCall arguments.
        for p in &func.params {
            if let Some(def) = &p.default {
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, def, out);
            }
        }
        collect_stmts_inline_callback_fast_fns(
            module,
            func,
            direct_funcs,
            parent_of,
            &func.body,
            out,
        );

        // Pattern 2: Single-write local closures at function top level — BOTH `const f = ...`
        // (`VarDecl { init: Some(MakeClosure) }`) AND hoisted `function f(...)` declarations
        // (`VarDecl { init: None }` + `Expr(Assign { target: Local|CellLocal, value: MakeClosure })`)
        // — that never escape via return/export/array/object/new/prop-mutation/identity-comparison.
        let mut write_counts: HashMap<LocalId, usize> = HashMap::new();
        let mut dummy_defs: HashMap<LocalId, ImmutableFnBinding> = HashMap::new();
        let mut dummy_disq: HashSet<LocalId> = HashSet::new();
        for p in &func.params {
            *write_counts.entry(p.local).or_insert(0) += 2;
            if let Some(def) = &p.default {
                count_expr_writes(def, &mut write_counts, &mut dummy_disq);
            }
        }
        count_stmts_writes(&func.body, &mut write_counts, &mut dummy_defs, &mut dummy_disq);

        // Hoisted `function f(...)` emits a pre-declaring `VarDecl { local, init: None }`
        // followed by `Expr(Assign { target: Local|CellLocal(local), value: MakeClosure })`.
        // Discount top-level `VarDecl { init: None }` so hoisted functions have write count 1!
        let mut empty_vardecls: HashMap<LocalId, usize> = HashMap::new();
        for stmt in &func.body {
            if let IrStmtKind::VarDecl {
                local,
                init: None,
                ..
            } = &stmt.kind
            {
                *empty_vardecls.entry(*local).or_insert(0) += 1;
            }
        }

        for stmt in &func.body {
            let candidate = match &stmt.kind {
                IrStmtKind::VarDecl {
                    local,
                    init: Some(init_expr),
                    ..
                } => match &init_expr.kind {
                    IrExprKind::MakeClosure { func_id, .. } => Some((*local, *func_id)),
                    _ => None,
                },
                IrStmtKind::Expr(expr) => match &expr.kind {
                    IrExprKind::Assign {
                        target: IrAssignTarget::Local(local) | IrAssignTarget::CellLocal(local),
                        value,
                    } => match &value.kind {
                        IrExprKind::MakeClosure { func_id, .. } => Some((*local, *func_id)),
                        _ => None,
                    },
                    _ => None,
                },
                _ => None,
            };
            if let Some((local, func_id)) = candidate {
                let raw_writes = write_counts.get(&local).copied().unwrap_or(0);
                let empty_decls = empty_vardecls.get(&local).copied().unwrap_or(0);
                if raw_writes.saturating_sub(empty_decls) == 1
                    && qualifies_as_fast_fn_target(module, direct_funcs, parent_of, func.id, func_id)
                    && is_local_binding_safe_for_fast_fn(module, func, local, &children_of)
                {
                    out.insert(func_id);
                }
            }
        }
    }
}

fn collect_stmts_inline_callback_fast_fns(
    module: &IrModule,
    func: &IrFunction,
    direct_funcs: &HashMap<FuncId, DirectFuncInfo>,
    parent_of: &HashMap<FuncId, FuncId>,
    stmts: &[IrStmt],
    out: &mut HashSet<FuncId>,
) {
    for stmt in stmts {
        match &stmt.kind {
            IrStmtKind::Empty
            | IrStmtKind::Debugger
            | IrStmtKind::Break(_)
            | IrStmtKind::Continue(_)
            | IrStmtKind::ExportAll { .. } => {}
            IrStmtKind::Expr(e)
            | IrStmtKind::Throw(e)
            | IrStmtKind::ExportNamed { value: e, .. }
            | IrStmtKind::ExportDefault { value: e } => {
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
            }
            IrStmtKind::Return(opt) | IrStmtKind::VarDecl { init: opt, .. } => {
                if let Some(e) = opt {
                    collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
                }
            }
            IrStmtKind::Block(s) => {
                collect_stmts_inline_callback_fast_fns(module, func, direct_funcs, parent_of, s, out);
            }
            IrStmtKind::If {
                cond,
                then_branch,
                else_branch,
            } => {
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, cond, out);
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    then_branch,
                    out,
                );
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    else_branch,
                    out,
                );
            }
            IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, cond, out);
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    body,
                    out,
                );
            }
            IrStmtKind::For {
                init,
                cond,
                update,
                body,
                ..
            } => {
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    init,
                    out,
                );
                if let Some(e) = cond {
                    collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
                }
                if let Some(e) = update {
                    collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
                }
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    body,
                    out,
                );
            }
            IrStmtKind::ForIn { object, body, .. } => {
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, object, out);
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    body,
                    out,
                );
            }
            IrStmtKind::ForOf { iterable, body, .. } => {
                collect_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    iterable,
                    out,
                );
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    body,
                    out,
                );
            }
            IrStmtKind::Switch {
                discriminant,
                cases,
                ..
            } => {
                collect_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    discriminant,
                    out,
                );
                for c in cases {
                    if let Some(t) = &c.test {
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            t,
                            out,
                        );
                    }
                    collect_stmts_inline_callback_fast_fns(
                        module,
                        func,
                        direct_funcs,
                        parent_of,
                        &c.consequent,
                        out,
                    );
                }
            }
            IrStmtKind::Try {
                body,
                catch,
                finally,
            } => {
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    body,
                    out,
                );
                if let Some(c) = catch {
                    collect_stmts_inline_callback_fast_fns(
                        module,
                        func,
                        direct_funcs,
                        parent_of,
                        &c.body,
                        out,
                    );
                }
                if let Some(f) = finally {
                    collect_stmts_inline_callback_fast_fns(
                        module,
                        func,
                        direct_funcs,
                        parent_of,
                        f,
                        out,
                    );
                }
            }
            IrStmtKind::Labeled { body, .. } => {
                collect_stmts_inline_callback_fast_fns(
                    module,
                    func,
                    direct_funcs,
                    parent_of,
                    std::slice::from_ref(body),
                    out,
                );
            }
        }
    }
}

fn collect_inline_callback_fast_fns(
    module: &IrModule,
    func: &IrFunction,
    direct_funcs: &HashMap<FuncId, DirectFuncInfo>,
    parent_of: &HashMap<FuncId, FuncId>,
    expr: &IrExpr,
    out: &mut HashSet<FuncId>,
) {
    match &expr.kind {
        IrExprKind::Call { callee, args } => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, callee, out);
            let safe_call = !is_unsafe_fast_fn_callee(callee, func);
            for a in args {
                match a {
                    IrCallArg::Expr(e) => {
                        if safe_call {
                            if let IrExprKind::MakeClosure { func_id, .. } = &e.kind {
                                let is_arrow = module
                                    .functions
                                    .get(func_id.0 as usize)
                                    .is_some_and(|f| f.kind == FunctionKind::Arrow);
                                if is_arrow
                                    && qualifies_as_fast_fn_target(
                                        module,
                                        direct_funcs,
                                        parent_of,
                                        func.id,
                                        *func_id,
                                    )
                                {
                                    out.insert(*func_id);
                                }
                            }
                        }
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            e,
                            out,
                        );
                    }
                    IrCallArg::Spread(e) => {
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            e,
                            out,
                        );
                    }
                }
            }
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, object, out);
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, property, out);
            let safe_method = match &property.kind {
                IrExprKind::String(name) => !is_unsafe_fast_fn_method(name),
                _ => false,
            };
            for a in args {
                match a {
                    IrCallArg::Expr(e) => {
                        if safe_method {
                            if let IrExprKind::MakeClosure { func_id, .. } = &e.kind {
                                let is_arrow = module
                                    .functions
                                    .get(func_id.0 as usize)
                                    .is_some_and(|f| f.kind == FunctionKind::Arrow);
                                if is_arrow
                                    && qualifies_as_fast_fn_target(
                                        module,
                                        direct_funcs,
                                        parent_of,
                                        func.id,
                                        *func_id,
                                    )
                                {
                                    out.insert(*func_id);
                                }
                            }
                        }
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            e,
                            out,
                        );
                    }
                    IrCallArg::Spread(e) => {
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            e,
                            out,
                        );
                    }
                }
            }
        }
        IrExprKind::New { callee, args } => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, callee, out);
            for a in args {
                let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
            }
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, object, out);
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, property, out);
        }
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, left, out);
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, right, out);
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, cond, out);
            collect_inline_callback_fast_fns(
                module,
                func,
                direct_funcs,
                parent_of,
                consequent,
                out,
            );
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, alternate, out);
        }
        IrExprKind::Assign { value, .. }
        | IrExprKind::CompoundAssign { value, .. }
        | IrExprKind::LogicalAssign { value, .. }
        | IrExprKind::Unary { operand: value, .. }
        | IrExprKind::Await(value) => {
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, value, out);
        }
        IrExprKind::Sequence(exprs) | IrExprKind::TemplateLiteral { exprs, .. } => {
            for e in exprs {
                collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
            }
        }
        IrExprKind::Array(elems) => {
            for el in elems {
                if let IrArrayElem::Expr(e) | IrArrayElem::Spread(e) = el {
                    collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, e, out);
                }
            }
        }
        IrExprKind::Object(props) => {
            for p in props {
                match p {
                    IrObjProp::KeyValue { key, value } => {
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            key,
                            out,
                        );
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            value,
                            out,
                        );
                    }
                    IrObjProp::Getter { key, func: f } | IrObjProp::Setter { key, func: f } => {
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            key,
                            out,
                        );
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            f,
                            out,
                        );
                    }
                    IrObjProp::Spread(e) => {
                        collect_inline_callback_fast_fns(
                            module,
                            func,
                            direct_funcs,
                            parent_of,
                            e,
                            out,
                        );
                    }
                }
            }
        }
        IrExprKind::BlockExpr { stmts, result } => {
            collect_stmts_inline_callback_fast_fns(
                module,
                func,
                direct_funcs,
                parent_of,
                stmts,
                out,
            );
            collect_inline_callback_fast_fns(module, func, direct_funcs, parent_of, result, out);
        }
        _ => {}
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum TrackedRef {
    Local(LocalId),
    Capture(sunbeam_ir::CaptureId),
}

impl TrackedRef {
    fn matches_expr(self, expr: &IrExpr) -> bool {
        match (self, &expr.kind) {
            (TrackedRef::Local(a), IrExprKind::Local(b) | IrExprKind::CellLocal(b)) => a == *b,
            (TrackedRef::Capture(a), IrExprKind::Capture(b) | IrExprKind::CellCapture(b)) => a == *b,
            _ => false,
        }
    }
}

fn is_local_binding_safe_for_fast_fn(
    module: &IrModule,
    func: &IrFunction,
    lid: LocalId,
    children_of: &HashMap<FuncId, Vec<FuncId>>,
) -> bool {
    let mut visited = HashSet::new();
    is_tracked_ref_safe_in_fn(module, func, TrackedRef::Local(lid), children_of, &mut visited)
}

fn is_tracked_ref_safe_in_fn(
    module: &IrModule,
    func: &IrFunction,
    tracked: TrackedRef,
    children_of: &HashMap<FuncId, Vec<FuncId>>,
    visited: &mut HashSet<(FuncId, u32, bool)>,
) -> bool {
    let key = match tracked {
        TrackedRef::Local(l) => (func.id, l.0, false),
        TrackedRef::Capture(c) => (func.id, c.0, true),
    };
    if !visited.insert(key) {
        return true;
    }

    for p in &func.params {
        if let Some(def) = &p.default {
            if !expr_uses_tracked_safely(def, func, tracked, false) {
                return false;
            }
        }
    }
    if !stmts_use_tracked_safely(&func.body, func, tracked) {
        return false;
    }

    // Check every child closure that captures this tracked ref!
    if let Some(children) = children_of.get(&func.id) {
        for &child_id in children {
            if let Some(child_fn) = module.functions.get(child_id.0 as usize) {
                for cap in &child_fn.captures {
                    let captures_us = match (tracked, cap.source) {
                        (TrackedRef::Local(l), CaptureSource::ParentLocal(cl)) => l == cl,
                        (TrackedRef::Capture(c), CaptureSource::ParentCapture(cc)) => c == cc,
                        _ => false,
                    };
                    if captures_us
                        && !is_tracked_ref_safe_in_fn(
                            module,
                            child_fn,
                            TrackedRef::Capture(cap.id),
                            children_of,
                            visited,
                        )
                    {
                        return false;
                    }
                }
            }
        }
    }
    true
}

fn stmts_use_tracked_safely(stmts: &[IrStmt], func: &IrFunction, tracked: TrackedRef) -> bool {
    for stmt in stmts {
        if !stmt_uses_tracked_safely(stmt, func, tracked) {
            return false;
        }
    }
    true
}

fn stmt_uses_tracked_safely(stmt: &IrStmt, func: &IrFunction, tracked: TrackedRef) -> bool {
    match &stmt.kind {
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => true,
        IrStmtKind::Expr(e) => expr_uses_tracked_safely(e, func, tracked, false),
        // Never allow returning, exporting, or throwing a `{ts_fast_fn}` local!
        IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => expr_uses_tracked_safely(e, func, tracked, true),
        IrStmtKind::Return(opt) => opt
            .as_ref()
            .map_or(true, |e| expr_uses_tracked_safely(e, func, tracked, true)),
        IrStmtKind::VarDecl { init, .. } => init
            .as_ref()
            .map_or(true, |e| expr_uses_tracked_safely(e, func, tracked, true)),
        IrStmtKind::Block(s) => stmts_use_tracked_safely(s, func, tracked),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            expr_uses_tracked_safely(cond, func, tracked, false)
                && stmts_use_tracked_safely(then_branch, func, tracked)
                && stmts_use_tracked_safely(else_branch, func, tracked)
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            expr_uses_tracked_safely(cond, func, tracked, false)
                && stmts_use_tracked_safely(body, func, tracked)
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            stmts_use_tracked_safely(init, func, tracked)
                && cond
                    .as_ref()
                    .map_or(true, |e| expr_uses_tracked_safely(e, func, tracked, false))
                && update
                    .as_ref()
                    .map_or(true, |e| expr_uses_tracked_safely(e, func, tracked, false))
                && stmts_use_tracked_safely(body, func, tracked)
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            target_uses_tracked_safely(target, func, tracked)
                && expr_uses_tracked_safely(object, func, tracked, true)
                && stmts_use_tracked_safely(body, func, tracked)
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            target_uses_tracked_safely(target, func, tracked)
                && expr_uses_tracked_safely(iterable, func, tracked, true)
                && stmts_use_tracked_safely(body, func, tracked)
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            expr_uses_tracked_safely(discriminant, func, tracked, true)
                && cases.iter().all(|c| {
                    c.test
                        .as_ref()
                        .map_or(true, |t| expr_uses_tracked_safely(t, func, tracked, true))
                        && stmts_use_tracked_safely(&c.consequent, func, tracked)
                })
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            stmts_use_tracked_safely(body, func, tracked)
                && catch
                    .as_ref()
                    .map_or(true, |c| stmts_use_tracked_safely(&c.body, func, tracked))
                && finally
                    .as_ref()
                    .map_or(true, |f| stmts_use_tracked_safely(f, func, tracked))
        }
        IrStmtKind::Labeled { body, .. } => stmt_uses_tracked_safely(body, func, tracked),
    }
}

fn target_uses_tracked_safely(target: &IrAssignTarget, func: &IrFunction, tracked: TrackedRef) -> bool {
    match target {
        IrAssignTarget::Member { object, property } => {
            // Writing `f.prop = ...` on the tracked function disqualifies it!
            !tracked.matches_expr(object)
                && expr_uses_tracked_safely(object, func, tracked, true)
                && expr_uses_tracked_safely(property, func, tracked, true)
        }
        IrAssignTarget::PrivateMember { object, .. } => {
            !tracked.matches_expr(object) && expr_uses_tracked_safely(object, func, tracked, true)
        }
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => {
            expr_uses_tracked_safely(super_class, func, tracked, true)
                && expr_uses_tracked_safely(property, func, tracked, true)
        }
        _ => true,
    }
}

/// Returns `true` iff every appearance of `tracked` inside `expr` is safe for `{ts_fast_fn}`.
/// When `forbid_direct` is `true`, a direct appearance of `tracked` itself is disallowed.
fn expr_uses_tracked_safely(
    expr: &IrExpr,
    func: &IrFunction,
    tracked: TrackedRef,
    forbid_direct: bool,
) -> bool {
    if tracked.matches_expr(expr) {
        return !forbid_direct;
    }
    match &expr.kind {
        // Calling `f(...)` is always safe; arguments are safe unless calling an unsafe callee.
        IrExprKind::Call { callee, args } => {
            let unsafe_callee = is_unsafe_fast_fn_callee(callee, func);
            expr_uses_tracked_safely(callee, func, tracked, false)
                && args.iter().all(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_uses_tracked_safely(e, func, tracked, unsafe_callee)
                })
        }
        // `new f(...)` disqualifies `f`!
        IrExprKind::New { callee, args } => {
            expr_uses_tracked_safely(callee, func, tracked, true)
                && args.iter().all(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_uses_tracked_safely(e, func, tracked, true)
                })
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            let safe_on_obj =
                matches!(&property.kind, IrExprKind::String(s) if matches!(s.as_str(), "call" | "apply" | "bind"));
            let unsafe_arg_method = match &property.kind {
                IrExprKind::String(s) => is_unsafe_fast_fn_method(s),
                _ => true,
            };
            expr_uses_tracked_safely(object, func, tracked, !safe_on_obj)
                && expr_uses_tracked_safely(property, func, tracked, true)
                && args.iter().all(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_uses_tracked_safely(e, func, tracked, unsafe_arg_method)
                })
        }
        IrExprKind::Member { object, property } => {
            let safe_prop = matches!(
                &property.kind,
                IrExprKind::String(s) if matches!(s.as_str(), "length" | "name" | "call" | "apply" | "bind")
            );
            expr_uses_tracked_safely(object, func, tracked, !safe_prop)
                && expr_uses_tracked_safely(property, func, tracked, true)
        }
        IrExprKind::Delete { object, property } => {
            expr_uses_tracked_safely(object, func, tracked, true)
                && expr_uses_tracked_safely(property, func, tracked, true)
        }
        IrExprKind::Binary { op, left, right } => {
            let is_cmp = matches!(
                op,
                sunbeam_ir::BinaryOp::Eq
                    | sunbeam_ir::BinaryOp::Neq
                    | sunbeam_ir::BinaryOp::StrictEq
                    | sunbeam_ir::BinaryOp::StrictNeq
                    | sunbeam_ir::BinaryOp::Instanceof
                    | sunbeam_ir::BinaryOp::In
            );
            expr_uses_tracked_safely(left, func, tracked, is_cmp || forbid_direct)
                && expr_uses_tracked_safely(right, func, tracked, is_cmp || forbid_direct)
        }
        IrExprKind::Logical { left, right, .. } => {
            expr_uses_tracked_safely(left, func, tracked, forbid_direct)
                && expr_uses_tracked_safely(right, func, tracked, forbid_direct)
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            expr_uses_tracked_safely(cond, func, tracked, false)
                && expr_uses_tracked_safely(consequent, func, tracked, forbid_direct)
                && expr_uses_tracked_safely(alternate, func, tracked, forbid_direct)
        }
        IrExprKind::Assign { target, value } => {
            // Allow `req.next = next` (non-exports/module property write), forbid escaping to global/capture.
            let forbid_val = match target {
                IrAssignTarget::Global(_)
                | IrAssignTarget::Capture(_)
                | IrAssignTarget::CellCapture(_) => true,
                IrAssignTarget::Local(lid) | IrAssignTarget::CellLocal(lid) => {
                    !matches!(tracked, TrackedRef::Local(tl) if *lid == tl)
                }
                IrAssignTarget::Member { object, .. } => {
                    matches!(object.kind, IrExprKind::ExportsObject | IrExprKind::ModuleObject)
                }
                _ => false,
            };
            target_uses_tracked_safely(target, func, tracked)
                && expr_uses_tracked_safely(value, func, tracked, forbid_val || forbid_direct)
        }
        IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            target_uses_tracked_safely(target, func, tracked)
                && expr_uses_tracked_safely(value, func, tracked, true)
        }
        IrExprKind::Update { target, .. } => target_uses_tracked_safely(target, func, tracked),
        IrExprKind::Unary { op, operand } => {
            let safe_unary = matches!(
                op,
                sunbeam_ir::UnaryOp::Typeof | sunbeam_ir::UnaryOp::LogNot | sunbeam_ir::UnaryOp::Void
            );
            expr_uses_tracked_safely(operand, func, tracked, !safe_unary)
        }
        IrExprKind::Sequence(exprs) => exprs.iter().enumerate().all(|(idx, e)| {
            let last = idx + 1 == exprs.len();
            expr_uses_tracked_safely(e, func, tracked, last && forbid_direct)
        }),
        // Disallow putting a tracked fast_fn inside Array/Object/OptionalChain/Yield/Await/Class/etc.
        IrExprKind::Array(elems) => elems.iter().all(|el| match el {
            IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => {
                expr_uses_tracked_safely(e, func, tracked, true)
            }
            IrArrayElem::Hole => true,
        }),
        IrExprKind::Object(props) => props.iter().all(|p| match p {
            IrObjProp::KeyValue { key, value } => {
                expr_uses_tracked_safely(key, func, tracked, true)
                    && expr_uses_tracked_safely(value, func, tracked, true)
            }
            IrObjProp::Getter { key, func: f } | IrObjProp::Setter { key, func: f } => {
                expr_uses_tracked_safely(key, func, tracked, true)
                    && expr_uses_tracked_safely(f, func, tracked, true)
            }
            IrObjProp::Spread(e) => expr_uses_tracked_safely(e, func, tracked, true),
        }),
        IrExprKind::OptionalChain { base, chain } => {
            expr_uses_tracked_safely(base, func, tracked, true)
                && chain.iter().all(|step| match step {
                    IrOptionalOp::Member { property, .. } => {
                        expr_uses_tracked_safely(property, func, tracked, true)
                    }
                    IrOptionalOp::Call { args, .. } => args.iter().all(|a| {
                        let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                        expr_uses_tracked_safely(e, func, tracked, true)
                    }),
                })
        }
        IrExprKind::TemplateLiteral { exprs, .. } => exprs
            .iter()
            .all(|e| expr_uses_tracked_safely(e, func, tracked, true)),
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            expr_uses_tracked_safely(tag, func, tracked, true)
                && this_expr
                    .as_ref()
                    .map_or(true, |t| expr_uses_tracked_safely(t, func, tracked, true))
                && exprs
                    .iter()
                    .all(|e| expr_uses_tracked_safely(e, func, tracked, true))
        }
        IrExprKind::Await(e)
        | IrExprKind::DynamicImport(e)
        | IrExprKind::Require(e)
        | IrExprKind::RequireResolve(e)
        | IrExprKind::PrivateMember { object: e, .. }
        | IrExprKind::ArrayRest { iterable: e, .. } => {
            expr_uses_tracked_safely(e, func, tracked, true)
        }
        IrExprKind::InitPrivate { object, value, .. } => {
            expr_uses_tracked_safely(object, func, tracked, true)
                && expr_uses_tracked_safely(value, func, tracked, true)
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => {
            expr_uses_tracked_safely(super_class, func, tracked, true)
                && expr_uses_tracked_safely(property, func, tracked, true)
        }
        IrExprKind::SuperCall { super_class, args } => {
            expr_uses_tracked_safely(super_class, func, tracked, true)
                && args.iter().all(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_uses_tracked_safely(e, func, tracked, true)
                })
        }
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => {
            expr_uses_tracked_safely(super_class, func, tracked, true)
                && expr_uses_tracked_safely(property, func, tracked, true)
                && args.iter().all(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    expr_uses_tracked_safely(e, func, tracked, true)
                })
        }
        IrExprKind::Yield { value, .. } => value
            .as_deref()
            .map_or(true, |e| expr_uses_tracked_safely(e, func, tracked, true)),
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            expr_uses_tracked_safely(source, func, tracked, true)
                && excluded_keys
                    .iter()
                    .all(|k| expr_uses_tracked_safely(k, func, tracked, true))
        }
        IrExprKind::Class {
            super_class,
            members,
            ..
        } => {
            super_class
                .as_deref()
                .map_or(true, |sc| expr_uses_tracked_safely(sc, func, tracked, true))
                && members.iter().all(|m| {
                    expr_uses_tracked_safely(&m.key, func, tracked, true)
                        && expr_uses_tracked_safely(&m.func, func, tracked, true)
                })
        }
        IrExprKind::BlockExpr { stmts, result } => {
            stmts_use_tracked_safely(stmts, func, tracked)
                && expr_uses_tracked_safely(result, func, tracked, forbid_direct)
        }
        _ => true,
    }
}
