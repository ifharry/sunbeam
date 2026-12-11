//! Lexical scope stack, variable resolution, closure capture propagation, and
//! post-lowering mutable-cell promotion for `sunbeam-frontend`.

use std::collections::{HashMap, HashSet};

use sunbeam_ir::{
    CaptureId, CaptureSource, FunctionKind, IrArrayElem, IrAssignTarget, IrCallArg, IrCapture,
    IrCatchClause, IrExpr, IrExprKind, IrFunction, IrLocal, IrObjProp, IrOptionalOp, IrParam,
    IrStmt, IrStmtKind, LocalId, SpanInfo,
};

/// How an identifier resolves within the active function stack.
#[derive(Debug, Clone)]
pub enum BindingResolution {
    /// Local variable in the current function.
    Local { id: LocalId, is_cell: bool },
    /// Variable captured from an enclosing function into the current function's `EnvTuple`.
    Capture { id: CaptureId, is_cell: bool },
    /// Live ESM named import: `(module_namespace_binding, exported_prop_name)`.
    ImportedNamed {
        module_binding: Box<BindingResolution>,
        export_name: String,
    },
    /// Live ESM default import with CJS/Node/OTP fallback: `("default" in mod) ? mod.default : mod`.
    ImportedDefault {
        module_binding: Box<BindingResolution>,
    },
    /// Free global identifier (e.g. `console`, `Math`, `Promise`, `undefined`).
    Global(String),
}

/// Entry stored inside a lexical block scope.
#[derive(Debug, Clone)]
pub enum ScopeEntry {
    Local(LocalId),
    /// Read-only ESM namespace import (`import * as ns from "..."`).
    ImportedNamespace {
        module_local: LocalId,
    },
    ImportedNamed {
        module_local: LocalId,
        export_name: String,
    },
    ImportedDefault {
        module_local: LocalId,
    },
}

/// Active class compilation context for resolving `super` and `#private` members.
#[derive(Debug, Clone)]
pub struct ClassContext {
    /// Unique brand identifier for `#private` fields on this class.
    pub brand: String,
    /// Optional local slot holding the evaluated `super_class` expression.
    pub super_local: Option<(usize, LocalId)>,
    /// Names of private methods declared on this class (so `obj.#m()` preserves `this`).
    pub private_methods: HashSet<String>,
}

/// Builder state for a single function currently being lowered.
#[derive(Debug)]
pub struct FuncBuilder {
    pub id: sunbeam_ir::FuncId,
    pub beam_name: String,
    pub js_name: String,
    pub arity: u32,
    pub kind: FunctionKind,
    pub is_strict: bool,
    pub is_arrow: bool,
    pub params: Vec<IrParam>,
    pub locals: Vec<IrLocal>,
    pub captures: Vec<IrCapture>,
    /// Deduplication map for captures in this function: `CaptureSource -> CaptureId`.
    pub capture_map: HashMap<CaptureSource, CaptureId>,
    /// Lexical block scopes inside this function.
    /// Normally index 0 is the function/module root scope (`root_scope_idx == 0`).
    /// For a named function expression (`function foo() { ... }`), index 0 holds the
    /// outer NFE self-binding (`foo`) and `root_scope_idx == 1` is the function's
    /// parameter/body root scope so parameters, `var`, `let`, `const`, `class`, and
    /// inner `function` declarations cleanly shadow the NFE name per ECMAScript §15.2.5.
    pub scopes: Vec<HashMap<String, ScopeEntry>>,
    /// Index of the function's parameter/body root scope inside `scopes` (`0` normally,
    /// `1` when `scopes[0]` is reserved for a named function expression self-binding).
    pub root_scope_idx: usize,
    /// Locals declared in this function that are exported from the module (`local -> export names`).
    pub exported_locals: HashMap<LocalId, Vec<String>>,
    /// Locals whose initial `VarDecl(undefined)` was already emitted at scope entry (Pass 2.5)
    /// so closures created before their initializer share the exact same heap cell.
    pub predeclared_locals: HashSet<LocalId>,
    /// Locals that have completed their one-time initialization (used to keep immutable
    /// captured locals unboxed as `is_cell = false` when initialized before capture).
    pub initialized_locals: HashSet<LocalId>,
    /// Locals captured by at least one nested closure.
    pub captured_locals: HashSet<LocalId>,
    /// Locals reassigned/mutated after initialization (or `var` assigned inside a loop).
    pub mutated_locals: HashSet<LocalId>,
    /// Current loop nesting depth within this function (for function-scoped `var` inside loops).
    pub loop_depth: u32,
    /// Counter for compiler-generated temporary locals.
    pub temp_counter: u32,
    pub uses_arguments: bool,
    pub uses_this: bool,
    /// Optional hidden local holding `arguments` for inner arrow functions to capture.
    pub arguments_local: Option<LocalId>,
    pub span: SpanInfo,
}

impl FuncBuilder {
    pub fn new(
        id: sunbeam_ir::FuncId,
        beam_name: String,
        js_name: String,
        kind: FunctionKind,
        is_arrow: bool,
        is_strict: bool,
        span: SpanInfo,
    ) -> Self {
        Self {
            id,
            beam_name,
            js_name,
            arity: 0,
            kind,
            is_strict,
            is_arrow,
            params: Vec::new(),
            locals: Vec::new(),
            captures: Vec::new(),
            capture_map: HashMap::new(),
            scopes: vec![HashMap::new()],
            root_scope_idx: 0,
            exported_locals: HashMap::new(),
            predeclared_locals: HashSet::new(),
            initialized_locals: HashSet::new(),
            captured_locals: HashSet::new(),
            mutated_locals: HashSet::new(),
            loop_depth: 0,
            temp_counter: 0,
            uses_arguments: false,
            uses_this: false,
            arguments_local: None,
            span,
        }
    }

    pub fn push_scope(&mut self) {
        self.scopes.push(HashMap::new());
    }

    pub fn pop_scope(&mut self) {
        if self.scopes.len() > self.root_scope_idx + 1 {
            self.scopes.pop();
        }
    }

    /// Push a dedicated parameter/body root scope above `scopes[0]` after binding a
    /// named function expression's own name in `scopes[0]`.
    pub fn enter_nfe_body_scope(&mut self) {
        debug_assert_eq!(self.scopes.len(), 1);
        self.scopes.push(HashMap::new());
        self.root_scope_idx = 1;
    }

    /// Returns `true` when the current innermost scope is the function/module root scope.
    pub fn is_at_root_scope(&self) -> bool {
        self.scopes.len() == self.root_scope_idx + 1
    }

    /// Returns the function/module parameter & body root scope.
    pub fn root_scope(&self) -> &HashMap<String, ScopeEntry> {
        &self.scopes[self.root_scope_idx]
    }

    /// Allocate a brand-new `LocalId` slot (not yet bound to any scope name).
    pub fn alloc_local(&mut self, name: impl Into<String>, is_cell: bool) -> LocalId {
        let id = LocalId(self.locals.len() as u32);
        self.locals.push(IrLocal {
            id,
            name: name.into(),
            is_cell,
        });
        id
    }

    /// Allocate a unique compiler temporary local slot.
    pub fn alloc_temp(&mut self, prefix: &str) -> LocalId {
        let n = self.temp_counter;
        self.temp_counter += 1;
        self.alloc_local(format!("__tsb_{prefix}_{n}"), false)
    }

    /// Declare a lexical binding in the current innermost block scope.
    pub fn declare_block(&mut self, name: &str) -> LocalId {
        if let Some(ScopeEntry::Local(existing)) = self.scopes.last().and_then(|s| s.get(name)) {
            return *existing;
        }
        let id = self.alloc_local(name, false);
        if let Some(scope) = self.scopes.last_mut() {
            scope.insert(name.to_string(), ScopeEntry::Local(id));
        }
        id
    }

    /// Declare a `var` / hoisted binding in the function's root scope (`root_scope_idx`).
    pub fn declare_hoisted(&mut self, name: &str) -> LocalId {
        let root_idx = self.root_scope_idx;
        if let Some(ScopeEntry::Local(existing)) = self.scopes[root_idx].get(name) {
            return *existing;
        }
        let id = self.alloc_local(name, false);
        self.scopes[root_idx].insert(name.to_string(), ScopeEntry::Local(id));
        id
    }

    /// Bind an existing `LocalId` under `name` in the current innermost block scope.
    pub fn bind_in_current_scope(&mut self, name: &str, entry: ScopeEntry) {
        if let Some(scope) = self.scopes.last_mut() {
            scope.insert(name.to_string(), entry);
        }
    }

    /// Bind an existing `LocalId` under `name` in the function's root scope.
    pub fn bind_in_root_scope(&mut self, name: &str, entry: ScopeEntry) {
        let root_idx = self.root_scope_idx;
        self.scopes[root_idx].insert(name.to_string(), entry);
    }

    /// Lookup a name in this function's lexical scopes (innermost to outermost).
    pub fn lookup_local(&self, name: &str) -> Option<&ScopeEntry> {
        for scope in self.scopes.iter().rev() {
            if let Some(entry) = scope.get(name) {
                return Some(entry);
            }
        }
        None
    }

    /// Record the one-time initialization of `lid`. If `lid` was already captured before
    /// being initialized (e.g., recursive/mutually recursive hoisted functions, forward
    /// `const`/class references) or was already initialized once, mark it mutated/cell.
    pub fn mark_initialized(&mut self, lid: LocalId) {
        if self.captured_locals.contains(&lid) || self.initialized_locals.contains(&lid) {
            self.mutated_locals.insert(lid);
            if self.captured_locals.contains(&lid) {
                self.locals[lid.0 as usize].is_cell = true;
            }
        } else {
            self.initialized_locals.insert(lid);
        }
    }

    /// Record a mutation/reassignment of `lid` (`Assign`, `CompoundAssign`, `LogicalAssign`,
    /// `Update`, destructuring assign, or `var` inside a loop). Promotes to a mutable cell
    /// immediately if `lid` is already captured.
    pub fn mark_mutated(&mut self, lid: LocalId) {
        self.mutated_locals.insert(lid);
        if self.captured_locals.contains(&lid) {
            self.locals[lid.0 as usize].is_cell = true;
        }
    }

    /// Record that `lid` is captured by an inner closure. Returns `true` iff `lid` requires
    /// a mutable heap cell (i.e. it has not yet been initialized, or we are inside a loop
    /// that mutated `lid`; any subsequent mutation after capture flips `is_cell = true` via
    /// `mark_mutated` + `reconcile_module_cell_captures`).
    pub fn mark_captured(&mut self, lid: LocalId) -> bool {
        self.captured_locals.insert(lid);
        if !self.initialized_locals.contains(&lid)
            || (self.loop_depth > 0 && self.mutated_locals.contains(&lid))
        {
            self.locals[lid.0 as usize].is_cell = true;
        }
        self.locals[lid.0 as usize].is_cell
    }

    /// Ensure a `CaptureSource` is present in `self.captures`, returning its `CaptureId`.
    pub fn ensure_capture(&mut self, name: &str, source: CaptureSource, is_cell: bool) -> CaptureId {
        if let Some(&cid) = self.capture_map.get(&source) {
            if is_cell {
                self.captures[cid.0 as usize].is_cell = true;
            }
            return cid;
        }
        let cid = CaptureId(self.captures.len() as u32);
        self.captures.push(IrCapture {
            id: cid,
            name: name.to_string(),
            source,
            is_cell,
        });
        self.capture_map.insert(source, cid);
        cid
    }

    /// Finalize this function builder into an `IrFunction`, promoting any locals
    /// that were captured by inner closures to mutable heap cells (`is_cell = true`)
    /// and ensuring any capture whose `is_cell` was flipped to `true` uniformly uses
    /// `CellCapture` across the entire function body.
    pub fn finish(mut self, mut body: Vec<IrStmt>) -> IrFunction {
        let cell_locals: HashSet<LocalId> = self
            .locals
            .iter()
            .filter(|l| l.is_cell)
            .map(|l| l.id)
            .collect();
        let cell_captures: HashSet<CaptureId> = self
            .captures
            .iter()
            .filter(|c| c.is_cell)
            .map(|c| c.id)
            .collect();

        if !cell_locals.is_empty() || !cell_captures.is_empty() {
            for param in &mut self.params {
                if cell_locals.contains(&param.local) {
                    param.is_cell = true;
                }
                if let Some(default_expr) = &mut param.default {
                    promote_expr(default_expr, &cell_locals, &cell_captures);
                }
            }
            for stmt in &mut body {
                promote_stmt(stmt, &cell_locals, &cell_captures);
            }
        }

        IrFunction {
            id: self.id,
            beam_name: self.beam_name,
            js_name: self.js_name,
            arity: self.arity,
            kind: self.kind,
            is_strict: self.is_strict,
            params: self.params,
            locals: self.locals,
            captures: self.captures,
            uses_arguments: self.uses_arguments,
            uses_this: self.uses_this,
            body,
            span: self.span,
        }
    }
}

/// Module-wide fixpoint reconciliation: if a parent local or capture was promoted to `is_cell`
/// AFTER a sibling closure had already finished lowering (e.g. `const get = () => x; const inc = () => ++x;`),
/// propagate `is_cell = true` down to all descendant closures and promote their `Capture -> CellCapture`.
pub fn reconcile_module_cell_captures(
    functions: &mut [IrFunction],
    parents: &[Option<sunbeam_ir::FuncId>],
) {
    let mut dirty = vec![false; functions.len()];
    loop {
        let mut changed = false;
        for fidx in 0..functions.len() {
            let Some(pid) = parents[fidx] else { continue };
            let pidx = pid.0 as usize;
            let cap_len = functions[fidx].captures.len();
            for cidx in 0..cap_len {
                if functions[fidx].captures[cidx].is_cell {
                    continue;
                }
                let parent_is_cell = match functions[fidx].captures[cidx].source {
                    CaptureSource::ParentLocal(lid) => functions[pidx].locals[lid.0 as usize].is_cell,
                    CaptureSource::ParentCapture(cid) => {
                        functions[pidx].captures[cid.0 as usize].is_cell
                    }
                    CaptureSource::ParentThis => false,
                };
                if parent_is_cell {
                    functions[fidx].captures[cidx].is_cell = true;
                    dirty[fidx] = true;
                    changed = true;
                }
            }
        }
        if !changed {
            break;
        }
    }

    for (fidx, was_dirty) in dirty.into_iter().enumerate() {
        if !was_dirty {
            continue;
        }
        let func = &mut functions[fidx];
        let cell_locals: HashSet<LocalId> = func
            .locals
            .iter()
            .filter(|l| l.is_cell)
            .map(|l| l.id)
            .collect();
        let cell_captures: HashSet<CaptureId> = func
            .captures
            .iter()
            .filter(|c| c.is_cell)
            .map(|c| c.id)
            .collect();
        for param in &mut func.params {
            if let Some(default_expr) = &mut param.default {
                promote_expr(default_expr, &cell_locals, &cell_captures);
            }
        }
        for stmt in &mut func.body {
            promote_stmt(stmt, &cell_locals, &cell_captures);
        }
    }
}

/// Resolve a name across the active function stack for a **read**, keeping immutable captured
/// variables unboxed (`is_cell = false`) whenever they are initialized before capture and never mutated.
pub fn resolve_name(stack: &mut [FuncBuilder], name: &str) -> BindingResolution {
    let cur = stack.len() - 1;

    // 1. Check current function's scopes first.
    if let Some(entry) = stack[cur].lookup_local(name).cloned() {
        return match entry {
            ScopeEntry::Local(id) | ScopeEntry::ImportedNamespace { module_local: id } => {
                BindingResolution::Local {
                    id,
                    is_cell: stack[cur].locals[id.0 as usize].is_cell,
                }
            }
            ScopeEntry::ImportedNamed {
                module_local,
                export_name,
            } => BindingResolution::ImportedNamed {
                module_binding: Box::new(BindingResolution::Local {
                    id: module_local,
                    is_cell: stack[cur].locals[module_local.0 as usize].is_cell,
                }),
                export_name,
            },
            ScopeEntry::ImportedDefault { module_local } => BindingResolution::ImportedDefault {
                module_binding: Box::new(BindingResolution::Local {
                    id: module_local,
                    is_cell: stack[cur].locals[module_local.0 as usize].is_cell,
                }),
            },
        };
    }

    // 2. Walk ancestor functions outward.
    for owner in (0..cur).rev() {
        if let Some(entry) = stack[owner].lookup_local(name).cloned() {
            return match entry {
                ScopeEntry::Local(owner_local) => {
                    let needs_cell = stack[owner].mark_captured(owner_local);
                    let cap_id = capture_local_from(stack, owner, owner_local, name, needs_cell);
                    BindingResolution::Capture {
                        id: cap_id,
                        is_cell: needs_cell,
                    }
                }
                ScopeEntry::ImportedNamespace { module_local } => {
                    let cap_id = capture_local_from(stack, owner, module_local, name, false);
                    BindingResolution::Capture {
                        id: cap_id,
                        is_cell: stack[owner].locals[module_local.0 as usize].is_cell,
                    }
                }
                ScopeEntry::ImportedNamed {
                    module_local,
                    export_name,
                } => {
                    let cap_id = capture_local_from(stack, owner, module_local, "__mod", false);
                    BindingResolution::ImportedNamed {
                        module_binding: Box::new(BindingResolution::Capture {
                            id: cap_id,
                            is_cell: stack[owner].locals[module_local.0 as usize].is_cell,
                        }),
                        export_name,
                    }
                }
                ScopeEntry::ImportedDefault { module_local } => {
                    let cap_id = capture_local_from(stack, owner, module_local, "__mod", false);
                    BindingResolution::ImportedDefault {
                        module_binding: Box::new(BindingResolution::Capture {
                            id: cap_id,
                            is_cell: stack[owner].locals[module_local.0 as usize].is_cell,
                        }),
                    }
                }
            };
        }
    }

    BindingResolution::Global(name.to_string())
}

/// Resolve a name across the active function stack for a **write** (assignment or update).
/// Marks the target binding as mutated and promotes it to a mutable cell if captured.
pub fn resolve_name_for_write(stack: &mut [FuncBuilder], name: &str) -> BindingResolution {
    let cur = stack.len() - 1;

    if let Some(entry) = stack[cur].lookup_local(name).cloned() {
        return match entry {
            ScopeEntry::Local(id) => {
                stack[cur].mark_mutated(id);
                BindingResolution::Local {
                    id,
                    is_cell: stack[cur].locals[id.0 as usize].is_cell,
                }
            }
            ScopeEntry::ImportedNamespace { module_local } => BindingResolution::Local {
                id: module_local,
                is_cell: stack[cur].locals[module_local.0 as usize].is_cell,
            },
            ScopeEntry::ImportedNamed {
                module_local,
                export_name,
            } => BindingResolution::ImportedNamed {
                module_binding: Box::new(BindingResolution::Local {
                    id: module_local,
                    is_cell: stack[cur].locals[module_local.0 as usize].is_cell,
                }),
                export_name,
            },
            ScopeEntry::ImportedDefault { module_local } => BindingResolution::ImportedDefault {
                module_binding: Box::new(BindingResolution::Local {
                    id: module_local,
                    is_cell: stack[cur].locals[module_local.0 as usize].is_cell,
                }),
            },
        };
    }

    for owner in (0..cur).rev() {
        if let Some(entry) = stack[owner].lookup_local(name).cloned() {
            return match entry {
                ScopeEntry::Local(owner_local) => {
                    // Mark captured BEFORE mutated so `mark_mutated` unconditionally promotes
                    // `owner_local.is_cell = true` even when `loop_depth == 0`.
                    stack[owner].mark_captured(owner_local);
                    stack[owner].mark_mutated(owner_local);
                    let cap_id = capture_local_from(stack, owner, owner_local, name, true);
                    BindingResolution::Capture {
                        id: cap_id,
                        is_cell: true,
                    }
                }
                ScopeEntry::ImportedNamespace { module_local } => BindingResolution::Capture {
                    id: capture_local_from(stack, owner, module_local, name, false),
                    is_cell: stack[owner].locals[module_local.0 as usize].is_cell,
                },
                ScopeEntry::ImportedNamed {
                    module_local,
                    export_name,
                } => BindingResolution::ImportedNamed {
                    module_binding: Box::new(BindingResolution::Capture {
                        id: capture_local_from(stack, owner, module_local, "__mod", false),
                        is_cell: stack[owner].locals[module_local.0 as usize].is_cell,
                    }),
                    export_name,
                },
                ScopeEntry::ImportedDefault { module_local } => BindingResolution::ImportedDefault {
                    module_binding: Box::new(BindingResolution::Capture {
                        id: capture_local_from(stack, owner, module_local, "__mod", false),
                        is_cell: stack[owner].locals[module_local.0 as usize].is_cell,
                    }),
                },
            };
        }
    }

    BindingResolution::Global(name.to_string())
}

/// Capture `owner_local` from `stack[owner]` down to the top of `stack`, returning the
/// `CaptureId` in the innermost function.
pub fn capture_local_from(
    stack: &mut [FuncBuilder],
    owner: usize,
    owner_local: LocalId,
    name: &str,
    mark_as_cell: bool,
) -> CaptureId {
    if mark_as_cell {
        stack[owner].locals[owner_local.0 as usize].is_cell = true;
    }
    let is_cell = stack[owner].locals[owner_local.0 as usize].is_cell;

    let mut source = CaptureSource::ParentLocal(owner_local);
    let mut last_cid = CaptureId(0);
    for depth in (owner + 1)..stack.len() {
        let cid = stack[depth].ensure_capture(name, source, is_cell);
        source = CaptureSource::ParentCapture(cid);
        last_cid = cid;
    }
    last_cid
}

/// Resolve `this` in the current function.
///
/// - In a non-arrow function, returns `IrExprKind::This` and marks `uses_this = true`.
/// - In an arrow function (or nested arrows), walks up to the nearest non-arrow function,
///   marks `uses_this = true` on it, and captures `ParentThis` down the arrow chain.
pub fn resolve_this(stack: &mut [FuncBuilder]) -> IrExprKind {
    let cur = stack.len() - 1;
    if !stack[cur].is_arrow {
        stack[cur].uses_this = true;
        return IrExprKind::This;
    }

    // Find nearest enclosing non-arrow function.
    let mut owner = cur;
    while owner > 0 && stack[owner].is_arrow {
        owner -= 1;
    }
    stack[owner].uses_this = true;

    let mut source = CaptureSource::ParentThis;
    let mut last_cid = CaptureId(0);
    for depth in (owner + 1)..=cur {
        let cid = stack[depth].ensure_capture("this", source, false);
        source = CaptureSource::ParentCapture(cid);
        last_cid = cid;
    }
    IrExprKind::Capture(last_cid)
}

/// Resolve `arguments` in the current function.
///
/// - In a non-arrow function (not `ModuleInit`), returns `IrExprKind::Arguments`.
/// - In an arrow function, captures the nearest enclosing non-arrow function's `arguments`.
pub fn resolve_arguments(stack: &mut [FuncBuilder]) -> IrExprKind {
    let cur = stack.len() - 1;
    if !stack[cur].is_arrow {
        if stack[cur].kind == FunctionKind::ModuleInit {
            return IrExprKind::Global("arguments".to_string());
        }
        stack[cur].uses_arguments = true;
        return IrExprKind::Arguments;
    }

    // Walk up to nearest non-arrow function.
    let mut owner = cur;
    while owner > 0 && stack[owner].is_arrow {
        owner -= 1;
    }
    if stack[owner].kind == FunctionKind::ModuleInit {
        return IrExprKind::Global("arguments".to_string());
    }
    stack[owner].uses_arguments = true;
    let arg_local = match stack[owner].arguments_local {
        Some(id) => id,
        None => {
            let id = stack[owner].alloc_local("__tsb_arguments", false);
            stack[owner].arguments_local = Some(id);
            id
        }
    };
    let cid = capture_local_from(stack, owner, arg_local, "arguments", false);
    IrExprKind::Capture(cid)
}

/// Resolve a `LocalId` living in `owner_depth` (such as a class's `__super_N` local)
/// into an `IrExprKind` usable in the current function.
pub fn load_from_depth(
    stack: &mut [FuncBuilder],
    owner_depth: usize,
    owner_local: LocalId,
    name: &str,
) -> IrExprKind {
    let cur = stack.len() - 1;
    if owner_depth == cur {
        let is_cell = stack[cur].locals[owner_local.0 as usize].is_cell;
        if is_cell {
            IrExprKind::CellLocal(owner_local)
        } else {
            IrExprKind::Local(owner_local)
        }
    } else {
        let cid = capture_local_from(stack, owner_depth, owner_local, name, false);
        let is_cell = stack[owner_depth].locals[owner_local.0 as usize].is_cell;
        if is_cell {
            IrExprKind::CellCapture(cid)
        } else {
            IrExprKind::Capture(cid)
        }
    }
}

/// Check if an exported local in `stack[cur]` has module export names to sync on mutation.
pub fn find_export_names_for_local(stack: &[FuncBuilder], name: &str) -> Vec<String> {
    let cur = stack.len() - 1;
    for depth in (0..=cur).rev() {
        if let Some(ScopeEntry::Local(local_id)) = stack[depth].lookup_local(name) {
            return stack[depth]
                .exported_locals
                .get(local_id)
                .cloned()
                .unwrap_or_default();
        }
    }
    Vec::new()
}

// ============================================================================
// Post-pass: promote captured locals (`Local` -> `CellLocal`) and cell captures
// (`Capture` -> `CellCapture`) so every reference is 100% consistent.
// ============================================================================

fn promote_stmt(stmt: &mut IrStmt, cells: &HashSet<LocalId>, cap_cells: &HashSet<CaptureId>) {
    match &mut stmt.kind {
        IrStmtKind::Empty | IrStmtKind::Break(_) | IrStmtKind::Continue(_) | IrStmtKind::Debugger => {}
        IrStmtKind::Expr(e) | IrStmtKind::Throw(e) | IrStmtKind::ExportDefault { value: e } => {
            promote_expr(e, cells, cap_cells);
        }
        IrStmtKind::ExportNamed { value, .. } => promote_expr(value, cells, cap_cells),
        IrStmtKind::ExportAll { .. } => {}
        IrStmtKind::Block(stmts) => {
            for s in stmts {
                promote_stmt(s, cells, cap_cells);
            }
        }
        IrStmtKind::VarDecl {
            local,
            init,
            is_cell,
        } => {
            if cells.contains(local) {
                *is_cell = true;
            }
            if let Some(e) = init {
                promote_expr(e, cells, cap_cells);
            }
        }
        IrStmtKind::Return(opt) => {
            if let Some(e) = opt {
                promote_expr(e, cells, cap_cells);
            }
        }
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            promote_expr(cond, cells, cap_cells);
            for s in then_branch {
                promote_stmt(s, cells, cap_cells);
            }
            for s in else_branch {
                promote_stmt(s, cells, cap_cells);
            }
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            promote_expr(cond, cells, cap_cells);
            for s in body {
                promote_stmt(s, cells, cap_cells);
            }
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            for s in init {
                promote_stmt(s, cells, cap_cells);
            }
            if let Some(e) = cond {
                promote_expr(e, cells, cap_cells);
            }
            if let Some(e) = update {
                promote_expr(e, cells, cap_cells);
            }
            for s in body {
                promote_stmt(s, cells, cap_cells);
            }
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            promote_target(target, cells, cap_cells);
            promote_expr(object, cells, cap_cells);
            for s in body {
                promote_stmt(s, cells, cap_cells);
            }
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            promote_target(target, cells, cap_cells);
            promote_expr(iterable, cells, cap_cells);
            for s in body {
                promote_stmt(s, cells, cap_cells);
            }
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            promote_expr(discriminant, cells, cap_cells);
            for c in cases {
                if let Some(t) = &mut c.test {
                    promote_expr(t, cells, cap_cells);
                }
                for s in &mut c.consequent {
                    promote_stmt(s, cells, cap_cells);
                }
            }
        }
        IrStmtKind::Labeled { body, .. } => promote_stmt(body, cells, cap_cells),
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            for s in body {
                promote_stmt(s, cells, cap_cells);
            }
            if let Some(IrCatchClause {
                binding,
                is_cell,
                body,
            }) = catch
            {
                if let Some(lid) = binding
                    && cells.contains(lid)
                {
                    *is_cell = true;
                }
                for s in body {
                    promote_stmt(s, cells, cap_cells);
                }
            }
            if let Some(fin) = finally {
                for s in fin {
                    promote_stmt(s, cells, cap_cells);
                }
            }
        }
    }
}

fn promote_target(
    target: &mut IrAssignTarget,
    cells: &HashSet<LocalId>,
    cap_cells: &HashSet<CaptureId>,
) {
    match target {
        IrAssignTarget::Local(id) if cells.contains(id) => {
            *target = IrAssignTarget::CellLocal(*id);
        }
        IrAssignTarget::Capture(id) if cap_cells.contains(id) => {
            *target = IrAssignTarget::CellCapture(*id);
        }
        IrAssignTarget::Member { object, property } => {
            promote_expr(object, cells, cap_cells);
            promote_expr(property, cells, cap_cells);
        }
        IrAssignTarget::PrivateMember { object, .. } => {
            promote_expr(object, cells, cap_cells);
        }
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => {
            promote_expr(super_class, cells, cap_cells);
            promote_expr(property, cells, cap_cells);
        }
        _ => {}
    }
}

fn promote_call_args(
    args: &mut [IrCallArg],
    cells: &HashSet<LocalId>,
    cap_cells: &HashSet<CaptureId>,
) {
    for arg in args {
        match arg {
            IrCallArg::Expr(e) | IrCallArg::Spread(e) => promote_expr(e, cells, cap_cells),
        }
    }
}

fn promote_expr(expr: &mut IrExpr, cells: &HashSet<LocalId>, cap_cells: &HashSet<CaptureId>) {
    match &mut expr.kind {
        IrExprKind::Local(id) if cells.contains(id) => {
            expr.kind = IrExprKind::CellLocal(*id);
        }
        IrExprKind::Capture(id) if cap_cells.contains(id) => {
            expr.kind = IrExprKind::CellCapture(*id);
        }
        IrExprKind::Undefined
        | IrExprKind::Null
        | IrExprKind::Bool(_)
        | IrExprKind::Int(_)
        | IrExprKind::Float(_)
        | IrExprKind::String(_)
        | IrExprKind::BigInt(_)
        | IrExprKind::RegExp { .. }
        | IrExprKind::JsonLiteral(_)
        | IrExprKind::This
        | IrExprKind::NewTarget
        | IrExprKind::Arguments
        | IrExprKind::ImportMetaUrl
        | IrExprKind::ModuleObject
        | IrExprKind::ExportsObject
        | IrExprKind::RequireFunction
        | IrExprKind::CjsFilename
        | IrExprKind::CjsDirname
        | IrExprKind::Local(_)
        | IrExprKind::CellLocal(_)
        | IrExprKind::Capture(_)
        | IrExprKind::CellCapture(_)
        | IrExprKind::Global(_)
        | IrExprKind::TypeofGlobal(_)
        | IrExprKind::Import(_)
        | IrExprKind::MakeClosure { .. } => {}

        IrExprKind::DynamicImport(e)
        | IrExprKind::Require(e)
        | IrExprKind::RequireResolve(e)
        | IrExprKind::Await(e)
        | IrExprKind::Unary { operand: e, .. }
        | IrExprKind::ArrayRest { iterable: e, .. } => promote_expr(e, cells, cap_cells),

        IrExprKind::Yield { value, .. } => {
            if let Some(e) = value {
                promote_expr(e, cells, cap_cells);
            }
        }
        IrExprKind::Class {
            super_class,
            members,
            ..
        } => {
            if let Some(sc) = super_class {
                promote_expr(sc, cells, cap_cells);
            }
            for m in members {
                promote_expr(&mut m.key, cells, cap_cells);
                promote_expr(&mut m.func, cells, cap_cells);
            }
        }
        IrExprKind::Array(elems) => {
            for elem in elems {
                match elem {
                    IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => {
                        promote_expr(e, cells, cap_cells)
                    }
                    IrArrayElem::Hole => {}
                }
            }
        }
        IrExprKind::Object(props) => {
            for p in props {
                match p {
                    IrObjProp::KeyValue { key, value } => {
                        promote_expr(key, cells, cap_cells);
                        promote_expr(value, cells, cap_cells);
                    }
                    IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                        promote_expr(key, cells, cap_cells);
                        promote_expr(func, cells, cap_cells);
                    }
                    IrObjProp::Spread(e) => promote_expr(e, cells, cap_cells),
                }
            }
        }
        IrExprKind::TemplateLiteral { exprs, .. } => {
            for e in exprs {
                promote_expr(e, cells, cap_cells);
            }
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            promote_expr(tag, cells, cap_cells);
            if let Some(t) = this_expr {
                promote_expr(t, cells, cap_cells);
            }
            for e in exprs {
                promote_expr(e, cells, cap_cells);
            }
        }
        IrExprKind::Member { object, property }
        | IrExprKind::Delete { object, property } => {
            promote_expr(object, cells, cap_cells);
            promote_expr(property, cells, cap_cells);
        }
        IrExprKind::PrivateMember { object, .. } => promote_expr(object, cells, cap_cells),
        IrExprKind::InitPrivate { object, value, .. } => {
            promote_expr(object, cells, cap_cells);
            promote_expr(value, cells, cap_cells);
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => {
            promote_expr(super_class, cells, cap_cells);
            promote_expr(property, cells, cap_cells);
        }
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            promote_expr(callee, cells, cap_cells);
            promote_call_args(args, cells, cap_cells);
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            promote_expr(object, cells, cap_cells);
            promote_expr(property, cells, cap_cells);
            promote_call_args(args, cells, cap_cells);
        }
        IrExprKind::SuperCall { super_class, args } => {
            promote_expr(super_class, cells, cap_cells);
            promote_call_args(args, cells, cap_cells);
        }
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => {
            promote_expr(super_class, cells, cap_cells);
            promote_expr(property, cells, cap_cells);
            promote_call_args(args, cells, cap_cells);
        }
        IrExprKind::OptionalChain { base, chain } => {
            promote_expr(base, cells, cap_cells);
            for op in chain {
                match op {
                    IrOptionalOp::Member { property, .. } => {
                        promote_expr(property, cells, cap_cells)
                    }
                    IrOptionalOp::Call { args, .. } => promote_call_args(args, cells, cap_cells),
                }
            }
        }
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            promote_expr(left, cells, cap_cells);
            promote_expr(right, cells, cap_cells);
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            promote_expr(cond, cells, cap_cells);
            promote_expr(consequent, cells, cap_cells);
            promote_expr(alternate, cells, cap_cells);
        }
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            promote_target(target, cells, cap_cells);
            promote_expr(value, cells, cap_cells);
        }
        IrExprKind::Update { target, .. } => promote_target(target, cells, cap_cells),
        IrExprKind::Sequence(exprs) => {
            for e in exprs {
                promote_expr(e, cells, cap_cells);
            }
        }
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            promote_expr(source, cells, cap_cells);
            for k in excluded_keys {
                promote_expr(k, cells, cap_cells);
            }
        }
        IrExprKind::BlockExpr { stmts, result } => {
            for s in stmts {
                promote_stmt(s, cells, cap_cells);
            }
            promote_expr(result, cells, cap_cells);
        }
    }
}
