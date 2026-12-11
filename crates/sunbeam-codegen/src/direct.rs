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

/// Module-wide analysis results consumed by `lib.rs`, `func.rs`, and `expr.rs`.
#[derive(Debug, Default)]
pub(crate) struct DirectCallAnalysis {
    /// Qualifying functions that get a fast `'__fn_<id>$direct'/direct_arity` entry.
    pub direct_funcs: HashMap<FuncId, DirectFuncInfo>,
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

    // 2. Build parent-function map & collect single-def immutable non-cell MakeClosure locals.
    for func in &module.functions {
        collect_child_parents(func, &mut analysis.parent_of);
        collect_immutable_fn_locals(func, &mut analysis.immutable_locals);
    }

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
