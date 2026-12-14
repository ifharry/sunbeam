//! Full OXC JavaScript/TypeScript AST -> `sunbeam-ir` lowering.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use oxc_ast::ast::*;
use oxc_span::GetSpan;

macro_rules! js_str {
    ($s:expr) => {{
        let __s = $s;
        __s.as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| __s.display().to_string())
    }};
}

/// Lower a `JSStr` into an `IrExpr`, preserving lone UTF-16 surrogates (e.g. `'\uD83D'`)
/// via `String.fromCharCode(...)` so the runtime produces exact 3-byte WTF-8 binaries.
macro_rules! js_str_expr {
    ($s:expr, $span:expr) => {{
        let __s = $s;
        if let Some(__valid) = __s.as_str() {
            IrExpr::new(IrExprKind::String(__valid.to_owned()), $span)
        } else {
            let __units: Vec<u16> = __s.encode_utf16().collect();
            lower_utf16_units_expr(&__units, $span)
        }
    }};
}
use oxc_syntax::operator::{
    AssignmentOperator, BinaryOperator, LogicalOperator, UnaryOperator, UpdateOperator,
};
use sunbeam_ir::{
    BinaryOp, ClassMemberKind, FuncId, FunctionKind, ImportSource, IrArrayElem, IrAssignTarget,
    IrCallArg, IrCatchClause, IrClassMember, IrExpr, IrExprKind, IrFunction, IrImport, IrModule,
    IrObjProp, IrOptionalOp, IrParam, IrStmt, IrStmtKind, IrSwitchCase, LocalId, LogicalOp,
    ModuleFormat, SpanInfo, UnaryOp, UpdateOp,
};

use crate::FrontendError;
use crate::parser::LineIndex;
use crate::resolver::{ModuleResolver, ResolvedImport};
use crate::scope::{
    BindingResolution, ClassContext, FuncBuilder, ScopeEntry, find_export_names_for_local,
    load_from_depth, reconcile_module_cell_captures, resolve_arguments, resolve_name,
    resolve_name_for_write, resolve_this,
};

/// Result of lowering a single module, including any newly discovered relative TS/JS files.
pub struct LoweredModule {
    pub ir: IrModule,
    pub dependencies: Vec<PathBuf>,
}

/// Stateful AST-to-IR lowerer for a single TypeScript/JavaScript module.
pub struct ModuleLowerer<'a> {
    file_path: &'a Path,
    source_path: String,
    module_atom: String,
    format: ModuleFormat,
    is_strict: bool,
    line_index: &'a LineIndex,
    resolver: &'a ModuleResolver,

    functions: Vec<Option<IrFunction>>,
    /// Immediate enclosing parent `FuncId` for each function slot (for module-wide cell reconciliation).
    func_parents: Vec<Option<FuncId>>,
    func_stack: Vec<FuncBuilder>,
    class_stack: Vec<ClassContext>,
    class_counter: u32,

    imports: Vec<IrImport>,
    import_seen: HashSet<(ImportSource, bool)>,
    require_map: Vec<(String, ImportSource)>,
    require_map_seen: HashSet<String>,
    /// Local variable names initialized via `createRequire(...)` so static string-literal
    /// calls like `req('./index.js')` in ESM `.mjs` files are discovered in the project graph.
    create_require_bindings: HashSet<String>,
    discovered_files: Vec<PathBuf>,

    /// Map from module specifier string -> local holding the evaluated import namespace object.
    imported_mod_locals: HashMap<String, LocalId>,
    /// Pre-scanned map from module-level variable name -> exported names (for live export syncing).
    module_export_map: HashMap<String, Vec<String>>,
}

impl<'a> ModuleLowerer<'a> {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        file_path: &'a Path,
        source_path: String,
        module_atom: String,
        format: ModuleFormat,
        is_strict: bool,
        line_index: &'a LineIndex,
        resolver: &'a ModuleResolver,
    ) -> Self {
        Self {
            file_path,
            source_path,
            module_atom,
            format,
            is_strict,
            line_index,
            resolver,
            functions: Vec::new(),
            func_parents: Vec::new(),
            func_stack: Vec::new(),
            class_stack: Vec::new(),
            class_counter: 0,
            imports: Vec::new(),
            import_seen: HashSet::new(),
            require_map: Vec::new(),
            require_map_seen: HashSet::new(),
            create_require_bindings: HashSet::new(),
            discovered_files: Vec::new(),
            imported_mod_locals: HashMap::new(),
            module_export_map: HashMap::new(),
        }
    }

    pub fn lower_program(mut self, program: &Program<'_>) -> Result<LoweredModule, FrontendError> {
        let init_span = self.span_of(program.span);
        let init_id = self.reserve_func_slot();
        let has_use_strict = program
            .directives
            .iter()
            .any(|d| d.directive.as_str() == "use strict");
        let is_strict = self.is_strict || has_use_strict || self.format == ModuleFormat::Esm;

        let init_builder = FuncBuilder::new(
            init_id,
            format!("__fn_{}_init", init_id.0),
            String::new(),
            FunctionKind::ModuleInit,
            false,
            is_strict,
            init_span,
        );
        self.func_stack.push(init_builder);

        // Pre-scan module-level exports so assignments to exported `let`/`var` sync `exports[name]`.
        self.prescan_module_exports(&program.body);

        let mut body = Vec::new();

        // 0. For CommonJS modules, bind `exports`, `module`, `__filename`, `__dirname` as real
        // mutable locals in the module's root scope (matching Node.js's CJS wrapper
        // `(function(exports, require, module, __filename, __dirname) { ... })`), so idioms like
        // `exports = module.exports = createDebug; exports.formatters = {};` work 100% faithfully!
        if self.format == ModuleFormat::Cjs {
            for (name, init_kind) in [
                ("exports", IrExprKind::ExportsObject),
                ("module", IrExprKind::ModuleObject),
                ("__filename", IrExprKind::CjsFilename),
                ("__dirname", IrExprKind::CjsDirname),
            ] {
                let lid = self.cur_fn_mut().declare_hoisted(name);
                self.cur_fn_mut().predeclared_locals.insert(lid);
                self.cur_fn_mut().mark_initialized(lid);
                body.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::Assign {
                            target: IrAssignTarget::Local(lid),
                            value: Box::new(IrExpr::new(init_kind, init_span)),
                        },
                        init_span,
                    )),
                    init_span,
                ));
            }
        }

        // 1. Lower all static ESM `import` declarations first (ESM hoisting semantics).
        for stmt in &program.body {
            if let Statement::ImportDeclaration(import_decl) = stmt {
                self.lower_import_declaration(import_decl, &mut body)?;
            }
        }

        // 2. Hoist top-level `var` and `function` declarations.
        self.hoist_statements(&program.body, true, &mut body)?;

        // 3. Lower remaining module statements in order.
        for stmt in &program.body {
            match stmt {
                Statement::ImportDeclaration(_) => {}
                Statement::FunctionDeclaration(_) => {}
                Statement::ExportDeclaration(exp)
                    if matches!(exp.declaration, Declaration::FunctionDeclaration(_)) => {}
                Statement::ExportDefaultDeclaration(exp)
                    if matches!(
                        &exp.declaration,
                        ExportDefaultDeclarationKind::FunctionDeclaration(f) if f.id.is_some()
                    ) => {}
                _ => {
                    self.lower_stmt(stmt, None, &mut body)?;
                }
            }
        }

        let init_builder = self.func_stack.pop().unwrap();
        let init_fn = init_builder.finish(body);
        self.functions[init_id.0 as usize] = Some(init_fn);

        let mut functions: Vec<IrFunction> = self
            .functions
            .into_iter()
            .enumerate()
            .map(|(i, f)| {
                f.unwrap_or_else(|| panic!("uninitialized function slot {i}"))
            })
            .collect();

        // Propagate any parent local/capture cell promotions to sibling & descendant closures
        // that finished lowering before a later mutation promoted the variable to a cell.
        reconcile_module_cell_captures(&mut functions, &self.func_parents);

        let ir = IrModule {
            module_atom: self.module_atom,
            source_path: self.source_path,
            format: self.format,
            is_strict,
            imports: self.imports,
            require_map: self.require_map,
            init_fn: init_id,
            functions,
        };

        Ok(LoweredModule {
            ir,
            dependencies: self.discovered_files,
        })
    }

    fn span_of(&self, span: oxc_span::Span) -> SpanInfo {
        self.line_index.span_info(span)
    }

    fn reserve_func_slot(&mut self) -> FuncId {
        let id = FuncId(self.functions.len() as u32);
        let parent = self.func_stack.last().map(|f| f.id);
        self.functions.push(None);
        self.func_parents.push(parent);
        id
    }

    fn cur_fn(&self) -> &FuncBuilder {
        self.func_stack.last().expect("empty func_stack")
    }

    fn cur_fn_mut(&mut self) -> &mut FuncBuilder {
        self.func_stack.last_mut().expect("empty func_stack")
    }

    fn record_import(&mut self, resolved: &ResolvedImport, is_side_effect_only: bool) {
        let key = (resolved.source.clone(), is_side_effect_only);
        if self.import_seen.insert(key) {
            self.imports.push(IrImport {
                source: resolved.source.clone(),
                is_side_effect_only,
            });
        }
        if let Some(p) = &resolved.file_path {
            self.discovered_files.push(p.clone());
        }
    }

    fn record_require_map(&mut self, specifier: String, source: ImportSource) {
        if self.require_map_seen.insert(specifier.clone()) {
            self.require_map.push((specifier, source));
        }
    }

    fn has_cjs_bindings(&self) -> bool {
        if self.format == ModuleFormat::Cjs {
            return true;
        }
        // Strict `.mjs` follows exact Node.js ESM rules (no CJS globals);
        // `.ts`/`.tsx` may still mix ESM syntax with CJS globals (`__dirname`, `require`, etc.).
        !matches!(
            self.file_path.extension().and_then(|e| e.to_str()),
            Some("mjs")
        )
    }

    fn resolve_and_record(
        &mut self,
        specifier: &str,
        is_side_effect_only: bool,
    ) -> Result<ImportSource, FrontendError> {
        let resolved = self.resolver.resolve(self.file_path, specifier)?;
        self.record_import(&resolved, is_side_effect_only);
        Ok(resolved.source)
    }

    fn prescan_module_exports(&mut self, stmts: &[Statement<'_>]) {
        for stmt in stmts {
            match stmt {
                Statement::ExportNamedDeclaration(decl) => {
                    if decl.export_kind.is_type() {
                        continue;
                    }
                    for spec in &decl.specifiers {
                        if spec.export_kind.is_type() {
                            continue;
                        }
                        let local = module_export_name_str(&spec.local);
                        let exported = module_export_name_str(&spec.exported);
                        self.module_export_map
                            .entry(local)
                            .or_default()
                            .push(exported);
                    }
                }
                Statement::ExportDeclaration(decl) => match &decl.declaration {
                    Declaration::VariableDeclaration(vd) => {
                        for d in &vd.declarations {
                            let mut names = Vec::new();
                            collect_binding_pattern_names(&d.id, &mut names);
                            for name in names {
                                self.module_export_map
                                    .entry(name.clone())
                                    .or_default()
                                    .push(name);
                            }
                        }
                    }
                    Declaration::FunctionDeclaration(f) => {
                        if let Some(id) = &f.id {
                            let name = id.name.to_string();
                            self.module_export_map
                                .entry(name.clone())
                                .or_default()
                                .push(name);
                        }
                    }
                    Declaration::ClassDeclaration(c) => {
                        if let Some(id) = &c.id {
                            let name = id.name.to_string();
                            self.module_export_map
                                .entry(name.clone())
                                .or_default()
                                .push(name);
                        }
                    }
                    _ => {}
                },
                _ => {}
            }
        }
    }

    fn register_module_export_names(&mut self, name: &str, local: LocalId) {
        if self.func_stack.len() == 1
            && let Some(exports) = self.module_export_map.get(name).cloned()
        {
            self.func_stack[0]
                .exported_locals
                .entry(local)
                .or_default()
                .extend(exports);
        }
    }

    // ========================================================================
    // Imports & Hoisting
    // ========================================================================

    fn lower_import_declaration(
        &mut self,
        decl: &ImportDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        if decl.import_kind.is_type() {
            return Ok(());
        }
        let span = self.span_of(decl.span);
        let spec_str = js_str!(decl.source.value);

        // If all specifiers are type-only (`import { type Foo } from ...`), skip completely.
        if let Some(specs) = &decl.specifiers
            && !specs.is_empty()
            && specs.iter().all(|s| {
                matches!(
                    s,
                    ImportDeclarationSpecifier::ImportSpecifier(is) if is.import_kind.is_type()
                )
            })
        {
            return Ok(());
        }

        let is_side_effect_only = decl
            .specifiers
            .as_ref()
            .is_none_or(|specs| specs.is_empty());

        let source = self.resolve_and_record(&spec_str, is_side_effect_only)?;

        if is_side_effect_only {
            out.push(IrStmt::new(
                IrStmtKind::Expr(IrExpr::new(IrExprKind::Import(source), span)),
                span,
            ));
            return Ok(());
        }

        let mod_local = if let Some(&existing) = self.imported_mod_locals.get(&spec_str) {
            existing
        } else {
            let lid = self.cur_fn_mut().alloc_temp("mod");
            self.cur_fn_mut().mark_initialized(lid);
            out.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: lid,
                    init: Some(IrExpr::new(IrExprKind::Import(source), span)),
                    is_cell: false,
                },
                span,
            ));
            self.imported_mod_locals.insert(spec_str, lid);
            lid
        };

        if let Some(specs) = &decl.specifiers {
            for spec in specs {
                match spec {
                    ImportDeclarationSpecifier::ImportNamespaceSpecifier(ns) => {
                        let local_name = ns.local.name.as_str();
                        self.cur_fn_mut().bind_in_root_scope(
                            local_name,
                            ScopeEntry::ImportedNamespace {
                                module_local: mod_local,
                            },
                        );
                    }
                    ImportDeclarationSpecifier::ImportDefaultSpecifier(def) => {
                        let local_name = def.local.name.as_str();
                        self.cur_fn_mut().bind_in_root_scope(
                            local_name,
                            ScopeEntry::ImportedDefault {
                                module_local: mod_local,
                            },
                        );
                    }
                    ImportDeclarationSpecifier::ImportSpecifier(named) => {
                        if named.import_kind.is_type() {
                            continue;
                        }
                        let export_name = module_export_name_str(&named.imported);
                        let local_name = named.local.name.as_str();
                        self.cur_fn_mut().bind_in_root_scope(
                            local_name,
                            ScopeEntry::ImportedNamed {
                                module_local: mod_local,
                                export_name,
                            },
                        );
                    }
                }
            }
        }

        Ok(())
    }

    fn hoist_statements(
        &mut self,
        stmts: &[Statement<'_>],
        is_module_top: bool,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let hoisted_fns = self.hoist_statements_predeclare(stmts, is_module_top, out);
        self.emit_hoisted_fns(hoisted_fns, out)
    }

    fn hoist_statements_predeclare<'b>(
        &mut self,
        stmts: &'b [Statement<'b>],
        is_module_top: bool,
        out: &mut Vec<IrStmt>,
    ) -> Vec<(&'b Function<'b>, LocalId, ExportFnKind)> {
        // Codegen prologue already initializes every non-parameter local in `func.locals` to
        // `undefined` (or `cell_new(undefined)` when `is_cell == true`). Therefore, at the
        // function/module root scope (`scopes.len() == 1`), we MUST NOT emit a duplicate
        // `VarDecl` for hoisted vars, functions, or pre-declared lexical bindings — doing so
        // would overwrite the prologue cell with a brand-new cell and orphan closures that
        // already captured the prologue cell! Inside nested blocks (`scopes.len() > 1`, which
        // may execute repeatedly inside a loop), emitting one `VarDecl(Undefined)` at block entry
        // allocates a fresh per-iteration cell before any block-hoisted closures capture it.
        let at_func_root = self.cur_fn().is_at_root_scope();

        // Pass 1: hoist all `var` declarations within this function (not crossing nested functions).
        let mut var_names = Vec::new();
        for stmt in stmts {
            collect_hoisted_vars_stmt(stmt, &mut var_names);
        }
        for name in var_names {
            if self.cur_fn().root_scope().contains_key(&name) {
                continue;
            }
            let lid = self.cur_fn_mut().declare_hoisted(&name);
            self.register_module_export_names(&name, lid);
            self.cur_fn_mut().predeclared_locals.insert(lid);
        }

        // Pass 2: pre-declare all top-level function declarations in this statement list so
        // recursive & mutually recursive functions resolve to each other's LocalIds before
        // bodies are lowered.
        let mut hoisted_fns: Vec<(&'b Function<'b>, LocalId, ExportFnKind)> = Vec::new();
        for stmt in stmts {
            match stmt {
                Statement::FunctionDeclaration(func) if func.body.is_some() && !func.declare => {
                    if let Some(id) = &func.id {
                        let name = id.name.as_str();
                        let lid = if is_module_top || at_func_root {
                            self.cur_fn_mut().declare_hoisted(name)
                        } else {
                            self.cur_fn_mut().declare_block(name)
                        };
                        self.register_module_export_names(name, lid);
                        if self.cur_fn_mut().predeclared_locals.insert(lid) && !at_func_root {
                            out.push(IrStmt::dummy(IrStmtKind::VarDecl {
                                local: lid,
                                init: Some(IrExpr::dummy(IrExprKind::Undefined)),
                                is_cell: false,
                            }));
                        }
                        hoisted_fns.push((func, lid, ExportFnKind::None));
                    }
                }
                Statement::ExportDeclaration(exp) if is_module_top => {
                    if let Declaration::FunctionDeclaration(func) = &exp.declaration
                        && func.body.is_some()
                        && !func.declare
                        && let Some(id) = &func.id
                    {
                        let name = id.name.as_str();
                        let lid = self.cur_fn_mut().declare_hoisted(name);
                        self.register_module_export_names(name, lid);
                        self.cur_fn_mut().predeclared_locals.insert(lid);
                        hoisted_fns.push((func, lid, ExportFnKind::Named));
                    }
                }
                Statement::ExportDefaultDeclaration(exp) if is_module_top => {
                    if let ExportDefaultDeclarationKind::FunctionDeclaration(func) =
                        &exp.declaration
                        && func.body.is_some()
                        && !func.declare
                        && let Some(id) = &func.id
                    {
                        let name = id.name.as_str();
                        let lid = self.cur_fn_mut().declare_hoisted(name);
                        self.register_module_export_names(name, lid);
                        self.cur_fn_mut().predeclared_locals.insert(lid);
                        hoisted_fns.push((func, lid, ExportFnKind::Default));
                    }
                }
                _ => {}
            }
        }

        // Pass 2.5: pre-declare direct-child `let`/`const`/`class` bindings in the current scope
        // BEFORE hoisted functions are built so hoisted functions and mutual-recursion closures
        // capture the exact same `{ts_cell, Ref}` that the later declaration initializes via `Assign`.
        let mut predecl_names = Vec::new();
        for stmt in stmts {
            match stmt {
                Statement::VariableDeclaration(vd)
                    if vd.kind != VariableDeclarationKind::Var && !vd.declare =>
                {
                    for d in &vd.declarations {
                        collect_binding_pattern_names(&d.id, &mut predecl_names);
                    }
                }
                Statement::ClassDeclaration(cls) if !cls.declare => {
                    if let Some(id) = &cls.id {
                        predecl_names.push(id.name.to_string());
                    }
                }
                Statement::ExportDeclaration(exp) if is_module_top => match &exp.declaration {
                    Declaration::VariableDeclaration(vd)
                        if vd.kind != VariableDeclarationKind::Var && !vd.declare =>
                    {
                        for d in &vd.declarations {
                            collect_binding_pattern_names(&d.id, &mut predecl_names);
                        }
                    }
                    Declaration::ClassDeclaration(cls) if !cls.declare => {
                        if let Some(id) = &cls.id {
                            predecl_names.push(id.name.to_string());
                        }
                    }
                    _ => {}
                },
                Statement::ExportDefaultDeclaration(exp) if is_module_top => {
                    if let ExportDefaultDeclarationKind::ClassDeclaration(cls) = &exp.declaration
                        && !cls.declare
                        && let Some(id) = &cls.id
                    {
                        predecl_names.push(id.name.to_string());
                    }
                }
                _ => {}
            }
        }
        for name in predecl_names {
            let already_in_scope = self
                .cur_fn()
                .scopes
                .last()
                .is_some_and(|s| s.contains_key(&name));
            if already_in_scope {
                continue;
            }
            let lid = self.cur_fn_mut().declare_block(&name);
            self.register_module_export_names(&name, lid);
            self.cur_fn_mut().predeclared_locals.insert(lid);
            if !at_func_root {
                out.push(IrStmt::dummy(IrStmtKind::VarDecl {
                    local: lid,
                    init: Some(IrExpr::dummy(IrExprKind::Undefined)),
                    is_cell: false,
                }));
            }
        }

        hoisted_fns
    }

    fn emit_hoisted_fns(
        &mut self,
        hoisted_fns: Vec<(&Function<'_>, LocalId, ExportFnKind)>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        // Pass 3: lower hoisted function bodies and assign them into their pre-allocated slots
        // via `Assign` (which promotes to `CellLocal` -> `cell_set` when captured, preserving
        // the exact cell already captured by recursive / mutually recursive closures!).
        for (func, lid, export_kind) in hoisted_fns {
            let span = self.span_of(func.span);
            let name = func.id.as_ref().map(|i| i.name.to_string()).unwrap_or_default();
            let closure = self.lower_function(func, &name, None, false)?;
            self.cur_fn_mut().mark_initialized(lid);
            out.push(IrStmt::new(
                IrStmtKind::Expr(IrExpr::new(
                    IrExprKind::Assign {
                        target: IrAssignTarget::Local(lid),
                        value: Box::new(closure),
                    },
                    span,
                )),
                span,
            ));
            match export_kind {
                ExportFnKind::None => {}
                ExportFnKind::Named => {
                    out.push(IrStmt::new(
                        IrStmtKind::ExportNamed {
                            name,
                            value: IrExpr::new(IrExprKind::Local(lid), span),
                        },
                        span,
                    ));
                }
                ExportFnKind::Default => {
                    out.push(IrStmt::new(
                        IrStmtKind::ExportDefault {
                            value: IrExpr::new(IrExprKind::Local(lid), span),
                        },
                        span,
                    ));
                }
            }
        }

        Ok(())
    }

    // ========================================================================
    // Statements
    // ========================================================================

    fn lower_stmt(
        &mut self,
        stmt: &Statement<'_>,
        label: Option<String>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(stmt.span());
        match stmt {
            Statement::EmptyStatement(_) => {
                if let Some(lbl) = label {
                    out.push(IrStmt::new(
                        IrStmtKind::Labeled {
                            label: lbl,
                            body: Box::new(IrStmt::new(IrStmtKind::Empty, span)),
                        },
                        span,
                    ));
                }
            }
            Statement::DebuggerStatement(_) => {
                out.push(IrStmt::new(IrStmtKind::Debugger, span));
            }
            Statement::ExpressionStatement(expr_stmt) => {
                let expr = self.lower_expr(&expr_stmt.expression)?;
                out.push(IrStmt::new(IrStmtKind::Expr(expr), span));
            }
            Statement::BlockStatement(block) => {
                let block_stmts = self.lower_block_stmts(&block.body)?;
                let ir_block = IrStmt::new(IrStmtKind::Block(block_stmts), span);
                if let Some(lbl) = label {
                    out.push(IrStmt::new(
                        IrStmtKind::Labeled {
                            label: lbl,
                            body: Box::new(ir_block),
                        },
                        span,
                    ));
                } else {
                    out.push(ir_block);
                }
            }
            Statement::VariableDeclaration(var_decl) => {
                self.lower_variable_declaration(var_decl, out)?;
            }
            Statement::FunctionDeclaration(func) => {
                // Already hoisted when in direct block/function body; handle fallback if standalone
                // (e.g. direct consequent of an `if` statement in sloppy mode).
                if func.body.is_some() && !func.declare {
                    if let Some(id) = &func.id {
                        let name = id.name.to_string();
                        let lid = self.cur_fn_mut().declare_block(&name);
                        let closure = self.lower_function(func, &name, None, false)?;
                        self.cur_fn_mut().mark_initialized(lid);
                        out.push(IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: lid,
                                init: Some(closure),
                                is_cell: false,
                            },
                            span,
                        ));
                    }
                }
            }
            Statement::ClassDeclaration(cls) => {
                if !cls.declare {
                    self.lower_class_declaration(cls, out)?;
                }
            }
            Statement::ReturnStatement(ret) => {
                let val = match &ret.argument {
                    Some(e) => Some(self.lower_expr(e)?),
                    None => None,
                };
                out.push(IrStmt::new(IrStmtKind::Return(val), span));
            }
            Statement::ThrowStatement(thr) => {
                let val = self.lower_expr(&thr.argument)?;
                out.push(IrStmt::new(IrStmtKind::Throw(val), span));
            }
            Statement::IfStatement(if_stmt) => {
                let cond = self.lower_expr(&if_stmt.test)?;
                let then_branch = self.lower_single_or_block(&if_stmt.consequent)?;
                let else_branch = match &if_stmt.alternate {
                    Some(alt) => self.lower_single_or_block(alt)?,
                    None => Vec::new(),
                };
                let ir_if = IrStmt::new(
                    IrStmtKind::If {
                        cond,
                        then_branch,
                        else_branch,
                    },
                    span,
                );
                if let Some(lbl) = label {
                    out.push(IrStmt::new(
                        IrStmtKind::Labeled {
                            label: lbl,
                            body: Box::new(ir_if),
                        },
                        span,
                    ));
                } else {
                    out.push(ir_if);
                }
            }
            Statement::WhileStatement(w) => {
                let cond = self.lower_expr(&w.test)?;
                self.cur_fn_mut().loop_depth += 1;
                let body = self.lower_single_or_block(&w.body)?;
                self.cur_fn_mut().loop_depth -= 1;
                out.push(IrStmt::new(
                    IrStmtKind::While { label, cond, body },
                    span,
                ));
            }
            Statement::DoWhileStatement(dw) => {
                self.cur_fn_mut().loop_depth += 1;
                let body = self.lower_single_or_block(&dw.body)?;
                self.cur_fn_mut().loop_depth -= 1;
                let cond = self.lower_expr(&dw.test)?;
                out.push(IrStmt::new(
                    IrStmtKind::DoWhile { label, body, cond },
                    span,
                ));
            }
            Statement::ForStatement(f) => {
                self.lower_for_statement(f, label, out)?;
            }
            Statement::ForInStatement(fi) => {
                self.lower_for_in_statement(fi, label, out)?;
            }
            Statement::ForOfStatement(fo) => {
                self.lower_for_of_statement(fo, label, out)?;
            }
            Statement::SwitchStatement(sw) => {
                let discriminant = self.lower_expr(&sw.discriminant)?;
                self.cur_fn_mut().push_scope();
                let mut cases = Vec::with_capacity(sw.cases.len());
                for c in &sw.cases {
                    let test = match &c.test {
                        Some(e) => Some(self.lower_expr(e)?),
                        None => None,
                    };
                    let mut consequent = Vec::new();
                    for s in &c.consequent {
                        self.lower_stmt(s, None, &mut consequent)?;
                    }
                    cases.push(IrSwitchCase { test, consequent });
                }
                self.cur_fn_mut().pop_scope();
                out.push(IrStmt::new(
                    IrStmtKind::Switch {
                        label,
                        discriminant,
                        cases,
                    },
                    span,
                ));
            }
            Statement::LabeledStatement(labeled) => {
                let lbl = labeled.label.name.to_string();
                self.lower_stmt(&labeled.body, Some(lbl), out)?;
            }
            Statement::BreakStatement(brk) => {
                let lbl = brk.label.as_ref().map(|l| l.name.to_string());
                out.push(IrStmt::new(IrStmtKind::Break(lbl), span));
            }
            Statement::ContinueStatement(cont) => {
                let lbl = cont.label.as_ref().map(|l| l.name.to_string());
                out.push(IrStmt::new(IrStmtKind::Continue(lbl), span));
            }
            Statement::TryStatement(tr) => {
                let body = self.lower_block_stmts(&tr.block.body)?;
                let catch = if let Some(handler) = &tr.handler {
                    self.cur_fn_mut().push_scope();
                    let mut catch_body = Vec::new();
                    let binding = if let Some(param) = &handler.param {
                        match &param.pattern {
                            BindingPattern::BindingIdentifier(ident) => {
                                let lid = self.cur_fn_mut().declare_block(ident.name.as_str());
                                self.cur_fn_mut().mark_initialized(lid);
                                Some(lid)
                            }
                            pattern => {
                                let tmp = self.cur_fn_mut().alloc_temp("catch");
                                self.lower_binding_pattern(
                                    pattern,
                                    IrExpr::new(IrExprKind::Local(tmp), self.span_of(param.span)),
                                    false,
                                    &mut catch_body,
                                )?;
                                Some(tmp)
                            }
                        }
                    } else {
                        None
                    };
                    self.hoist_statements(&handler.body.body, false, &mut catch_body)?;
                    for s in &handler.body.body {
                        if !matches!(s, Statement::FunctionDeclaration(_)) {
                            self.lower_stmt(s, None, &mut catch_body)?;
                        }
                    }
                    self.cur_fn_mut().pop_scope();
                    Some(IrCatchClause {
                        binding,
                        is_cell: false,
                        body: catch_body,
                    })
                } else {
                    None
                };
                let finally = if let Some(fin) = &tr.finalizer {
                    Some(self.lower_block_stmts(&fin.body)?)
                } else {
                    None
                };
                out.push(IrStmt::new(
                    IrStmtKind::Try {
                        body,
                        catch,
                        finally,
                    },
                    span,
                ));
            }
            Statement::WithStatement(with_stmt) => {
                // Best-effort support: evaluate the object expression for side effects and execute body.
                let obj = self.lower_expr(&with_stmt.object)?;
                out.push(IrStmt::new(IrStmtKind::Expr(obj), span));
                let body = self.lower_single_or_block(&with_stmt.body)?;
                out.push(IrStmt::new(IrStmtKind::Block(body), span));
            }
            Statement::ImportDeclaration(import_decl) => {
                self.lower_import_declaration(import_decl, out)?;
            }
            Statement::ExportDeclaration(exp) => {
                self.lower_export_declaration(exp, out)?;
            }
            Statement::ExportNamedDeclaration(exp) => {
                self.lower_export_named_declaration(exp, out)?;
            }
            Statement::ExportFromDeclaration(exp) => {
                self.lower_export_from_declaration(exp, out)?;
            }
            Statement::ExportDefaultDeclaration(exp) => {
                self.lower_export_default_declaration(exp, out)?;
            }
            Statement::ExportAllDeclaration(exp) => {
                self.lower_export_all_declaration(exp, out)?;
            }
            Statement::TSExportAssignment(ts_exp) => {
                let val = self.lower_expr(&ts_exp.expression)?;
                out.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::Assign {
                            target: IrAssignTarget::Member {
                                object: Box::new(IrExpr::new(IrExprKind::ModuleObject, span)),
                                property: Box::new(IrExpr::new(
                                    IrExprKind::String("exports".into()),
                                    span,
                                )),
                            },
                            value: Box::new(val),
                        },
                        span,
                    )),
                    span,
                ));
            }
            Statement::TSImportEqualsDeclaration(ts_imp) => {
                if !ts_imp.import_kind.is_type() {
                    let local_name = ts_imp.id.name.as_str();
                    let init = match &ts_imp.module_reference {
                        TSModuleReference::ExternalModuleReference(ext) => {
                            let spec = js_str!(ext.expression.value);
                            let source = self.resolve_and_record(&spec, false)?;
                            IrExpr::new(IrExprKind::Import(source), span)
                        }
                        ref other => self.lower_ts_module_ref_expr(other, span)?,
                    };
                    let lid = self.cur_fn_mut().declare_block(local_name);
                    self.cur_fn_mut().mark_initialized(lid);
                    out.push(IrStmt::new(
                        IrStmtKind::VarDecl {
                            local: lid,
                            init: Some(init),
                            is_cell: false,
                        },
                        span,
                    ));
                }
            }
            // Pure TypeScript declarations stripped/ignored at runtime
            Statement::TSTypeAliasDeclaration(_)
            | Statement::TSInterfaceDeclaration(_)
            | Statement::TSEnumDeclaration(_)
            | Statement::TSExternalModuleDeclaration(_)
            | Statement::TSNamespaceDeclaration(_)
            | Statement::TSGlobalDeclaration(_)
            | Statement::TSNamespaceExportDeclaration(_) => {}
        }
        Ok(())
    }

    fn lower_ts_module_ref_expr(
        &mut self,
        mref: &TSModuleReference<'_>,
        span: SpanInfo,
    ) -> Result<IrExpr, FrontendError> {
        match mref {
            TSModuleReference::IdentifierReference(id) => {
                Ok(self.lower_identifier_read(id.name.as_str(), span))
            }
            TSModuleReference::QualifiedName(qn) => {
                let left = self.lower_ts_type_name_expr(&qn.left, span)?;
                let prop = IrExpr::new(IrExprKind::String(qn.right.name.to_string()), span);
                Ok(IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(left),
                        property: Box::new(prop),
                    },
                    span,
                ))
            }
            TSModuleReference::ExternalModuleReference(ext) => {
                let spec = js_str!(ext.expression.value);
                let source = self.resolve_and_record(&spec, false)?;
                Ok(IrExpr::new(IrExprKind::Import(source), span))
            }
        }
    }

    fn lower_ts_type_name_expr(
        &mut self,
        tn: &TSTypeName<'_>,
        span: SpanInfo,
    ) -> Result<IrExpr, FrontendError> {
        match tn {
            TSTypeName::IdentifierReference(id) => {
                Ok(self.lower_identifier_read(id.name.as_str(), span))
            }
            TSTypeName::QualifiedName(qn) => {
                let left = self.lower_ts_type_name_expr(&qn.left, span)?;
                let prop = IrExpr::new(IrExprKind::String(qn.right.name.to_string()), span);
                Ok(IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(left),
                        property: Box::new(prop),
                    },
                    span,
                ))
            }
            TSTypeName::ThisExpression(_) => {
                Ok(IrExpr::new(resolve_this(&mut self.func_stack), span))
            }
        }
    }

    fn lower_block_stmts(&mut self, stmts: &[Statement<'_>]) -> Result<Vec<IrStmt>, FrontendError> {
        self.cur_fn_mut().push_scope();
        let mut out = Vec::new();
        self.hoist_statements(stmts, false, &mut out)?;
        for s in stmts {
            if !matches!(s, Statement::FunctionDeclaration(_)) {
                self.lower_stmt(s, None, &mut out)?;
            }
        }
        self.cur_fn_mut().pop_scope();
        Ok(out)
    }

    fn lower_single_or_block(&mut self, stmt: &Statement<'_>) -> Result<Vec<IrStmt>, FrontendError> {
        match stmt {
            Statement::BlockStatement(block) => self.lower_block_stmts(&block.body),
            other => {
                let mut out = Vec::new();
                self.lower_stmt(other, None, &mut out)?;
                Ok(out)
            }
        }
    }

    fn lower_variable_declaration(
        &mut self,
        decl: &VariableDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        if decl.declare {
            return Ok(());
        }
        let is_var = decl.kind == VariableDeclarationKind::Var;
        for declarator in &decl.declarations {
            if let Some(init_ast) = &declarator.init
                && is_create_require_call(init_ast)
                && let BindingPattern::BindingIdentifier(id) = &declarator.id
            {
                self.create_require_bindings.insert(id.name.to_string());
            }
            let span = self.span_of(declarator.span);
            let init_expr = match &declarator.init {
                Some(e) => Some(self.lower_expr(e)?),
                None => None,
            };
            if is_var {
                if let Some(init) = init_expr {
                    self.lower_binding_pattern(&declarator.id, init, true, out)?;
                } else {
                    // Ensure all names exist in root scope (already hoisted, no-op if present).
                    let mut names = Vec::new();
                    collect_binding_pattern_names(&declarator.id, &mut names);
                    for name in names {
                        self.cur_fn_mut().declare_hoisted(&name);
                    }
                }
            } else {
                let val = init_expr.unwrap_or_else(|| IrExpr::new(IrExprKind::Undefined, span));
                self.lower_binding_pattern(&declarator.id, val, false, out)?;
            }
        }
        Ok(())
    }

    /// Lower a `for` loop, preserving per-iteration lexical `let` bindings so closures
    /// created inside `for (let i = 0; i < n; i++)` capture a fresh cell on each iteration.
    fn lower_for_statement(
        &mut self,
        f: &ForStatement<'_>,
        label: Option<String>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(f.span);
        self.cur_fn_mut().push_scope();

        let mut init_stmts = Vec::new();
        let mut lexical_loop_vars: Vec<LocalId> = Vec::new();

        if let Some(init) = &f.init {
            match init {
                ForStatementInit::VariableDeclaration(vd) => {
                    let is_lexical = vd.kind != VariableDeclarationKind::Var;
                    self.lower_variable_declaration(vd, &mut init_stmts)?;
                    if is_lexical {
                        let mut names = Vec::new();
                        for d in &vd.declarations {
                            collect_binding_pattern_names(&d.id, &mut names);
                        }
                        for name in names {
                            if let Some(ScopeEntry::Local(lid)) = self.cur_fn().lookup_local(&name)
                            {
                                lexical_loop_vars.push(*lid);
                            }
                        }
                    }
                }
                _ => {
                    if let Some(expr) = init.as_expression() {
                        let e = self.lower_expr(expr)?;
                        init_stmts.push(IrStmt::new(IrStmtKind::Expr(e), span));
                    }
                }
            }
        }

        let cond = match &f.test {
            Some(e) => Some(self.lower_expr(e)?),
            None => None,
        };
        self.cur_fn_mut().loop_depth += 1;
        let update = match &f.update {
            Some(e) => Some(self.lower_expr(e)?),
            None => None,
        };
        let body = self.lower_single_or_block(&f.body)?;
        self.cur_fn_mut().loop_depth -= 1;

        self.cur_fn_mut().pop_scope();

        // Check if any lexical loop variable was captured by a closure inside cond/update/body.
        let has_captured_lex = lexical_loop_vars
            .iter()
            .any(|lid| self.cur_fn().locals[lid.0 as usize].is_cell);

        if has_captured_lex {
            // Emit ECMAScript-compliant per-iteration fresh cell binding:
            //   <init_stmts>
            //   let __first = true;
            //   while (true) {
            //     if (!__first) {
            //       for each captured lid: let __copy = lid; VarDecl(lid, __copy, is_cell: true);
            //       <update>;
            //     }
            //     __first = false;
            //     if (!(<cond>)) break;
            //     <body>
            //   }
            let first_lid = self.cur_fn_mut().alloc_temp("for_first");
            let mut wrapper = init_stmts;
            wrapper.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: first_lid,
                    init: Some(IrExpr::new(IrExprKind::Bool(true), span)),
                    is_cell: false,
                },
                span,
            ));

            let mut after_first = Vec::new();
            for lid in &lexical_loop_vars {
                if self.cur_fn().locals[lid.0 as usize].is_cell {
                    let copy_lid = self.cur_fn_mut().alloc_temp("iter_val");
                    after_first.push(IrStmt::new(
                        IrStmtKind::VarDecl {
                            local: copy_lid,
                            init: Some(IrExpr::new(IrExprKind::Local(*lid), span)),
                            is_cell: false,
                        },
                        span,
                    ));
                    after_first.push(IrStmt::new(
                        IrStmtKind::VarDecl {
                            local: *lid,
                            init: Some(IrExpr::new(IrExprKind::Local(copy_lid), span)),
                            is_cell: true,
                        },
                        span,
                    ));
                }
            }
            if let Some(upd) = update {
                after_first.push(IrStmt::new(IrStmtKind::Expr(upd), span));
            }

            let mut loop_body = Vec::new();
            loop_body.push(IrStmt::new(
                IrStmtKind::If {
                    cond: IrExpr::new(
                        IrExprKind::Unary {
                            op: UnaryOp::LogNot,
                            operand: Box::new(IrExpr::new(IrExprKind::Local(first_lid), span)),
                        },
                        span,
                    ),
                    then_branch: after_first,
                    else_branch: Vec::new(),
                },
                span,
            ));
            loop_body.push(IrStmt::new(
                IrStmtKind::Expr(IrExpr::new(
                    IrExprKind::Assign {
                        target: IrAssignTarget::Local(first_lid),
                        value: Box::new(IrExpr::new(IrExprKind::Bool(false), span)),
                    },
                    span,
                )),
                span,
            ));
            if let Some(c) = cond {
                loop_body.push(IrStmt::new(
                    IrStmtKind::If {
                        cond: IrExpr::new(
                            IrExprKind::Unary {
                                op: UnaryOp::LogNot,
                                operand: Box::new(c),
                            },
                            span,
                        ),
                        then_branch: vec![IrStmt::new(IrStmtKind::Break(None), span)],
                        else_branch: Vec::new(),
                    },
                    span,
                ));
            }
            loop_body.extend(body);

            wrapper.push(IrStmt::new(
                IrStmtKind::While {
                    label,
                    cond: IrExpr::new(IrExprKind::Bool(true), span),
                    body: loop_body,
                },
                span,
            ));
            out.push(IrStmt::new(IrStmtKind::Block(wrapper), span));
        } else {
            out.push(IrStmt::new(
                IrStmtKind::For {
                    label,
                    init: init_stmts,
                    cond,
                    update,
                    body,
                },
                span,
            ));
        }

        Ok(())
    }

    fn lower_for_in_statement(
        &mut self,
        fi: &ForInStatement<'_>,
        label: Option<String>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(fi.span);
        let object = self.lower_expr(&fi.right)?;
        let (target, body) = self.lower_for_each_left_and_body(&fi.left, &fi.body, span)?;
        out.push(IrStmt::new(
            IrStmtKind::ForIn {
                label,
                target,
                object,
                body,
            },
            span,
        ));
        Ok(())
    }

    fn lower_for_of_statement(
        &mut self,
        fo: &ForOfStatement<'_>,
        label: Option<String>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(fo.span);
        let iterable = self.lower_expr(&fo.right)?;
        let (target, body) = self.lower_for_each_left_and_body(&fo.left, &fo.body, span)?;
        out.push(IrStmt::new(
            IrStmtKind::ForOf {
                label,
                is_await: fo.r#await,
                target,
                iterable,
                body,
            },
            span,
        ));
        Ok(())
    }

    fn lower_for_each_left_and_body(
        &mut self,
        left: &ForStatementLeft<'_>,
        body_stmt: &Statement<'_>,
        span: SpanInfo,
    ) -> Result<(IrAssignTarget, Vec<IrStmt>), FrontendError> {
        self.cur_fn_mut().push_scope();
        self.cur_fn_mut().loop_depth += 1;
        let iter_tmp = self.cur_fn_mut().alloc_temp("iter");
        let mut body = Vec::new();

        match left {
            ForStatementLeft::VariableDeclaration(vd) => {
                let is_var = vd.kind == VariableDeclarationKind::Var;
                if let Some(decl) = vd.declarations.first() {
                    self.lower_binding_pattern(
                        &decl.id,
                        IrExpr::new(IrExprKind::Local(iter_tmp), span),
                        is_var,
                        &mut body,
                    )?;
                }
            }
            other => {
                if let Some(assign_target) = other.as_assignment_target() {
                    let assign_expr = self.lower_assign_to_target(
                        assign_target,
                        IrExpr::new(IrExprKind::Local(iter_tmp), span),
                        span,
                    )?;
                    body.push(IrStmt::new(IrStmtKind::Expr(assign_expr), span));
                }
            }
        }

        let user_body = self.lower_single_or_block(body_stmt)?;
        body.extend(user_body);
        self.cur_fn_mut().loop_depth -= 1;
        self.cur_fn_mut().pop_scope();
        Ok((IrAssignTarget::Local(iter_tmp), body))
    }

    // ========================================================================
    // Exports
    // ========================================================================

    fn lower_export_declaration(
        &mut self,
        exp: &ExportDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(exp.span);
        match &exp.declaration {
            Declaration::VariableDeclaration(vd) => {
                if vd.declare {
                    return Ok(());
                }
                self.lower_variable_declaration(vd, out)?;
                for d in &vd.declarations {
                    let mut names = Vec::new();
                    collect_binding_pattern_names(&d.id, &mut names);
                    for name in names {
                        let val = self.lower_identifier_read(&name, span);
                        out.push(IrStmt::new(
                            IrStmtKind::ExportNamed { name, value: val },
                            span,
                        ));
                    }
                }
            }
            Declaration::FunctionDeclaration(func) => {
                if func.body.is_some() && !func.declare {
                    if let Some(id) = &func.id {
                        let name = id.name.to_string();
                        let lid = self.cur_fn_mut().declare_hoisted(&name);
                        let closure = self.lower_function(func, &name, None, false)?;
                        out.push(IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: lid,
                                init: Some(closure),
                                is_cell: false,
                            },
                            span,
                        ));
                        out.push(IrStmt::new(
                            IrStmtKind::ExportNamed {
                                name,
                                value: IrExpr::new(IrExprKind::Local(lid), span),
                            },
                            span,
                        ));
                    }
                }
            }
            Declaration::ClassDeclaration(cls) => {
                if !cls.declare {
                    self.lower_class_declaration(cls, out)?;
                    if let Some(id) = &cls.id {
                        let name = id.name.to_string();
                        let val = self.lower_identifier_read(&name, span);
                        out.push(IrStmt::new(
                            IrStmtKind::ExportNamed { name, value: val },
                            span,
                        ));
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn lower_export_named_declaration(
        &mut self,
        exp: &ExportNamedDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        if exp.export_kind.is_type() {
            return Ok(());
        }
        let span = self.span_of(exp.span);
        for spec in &exp.specifiers {
            if spec.export_kind.is_type() {
                continue;
            }
            let local_name = module_export_name_str(&spec.local);
            let exported_name = module_export_name_str(&spec.exported);
            // If re-exporting an imported binding (`import { x } from './a'; export { x as y };`),
            // emit a live getter on `ExportsObject` so mutations in './a' are observed live.
            match self.cur_fn().lookup_local(&local_name).cloned() {
                Some(ScopeEntry::ImportedNamed {
                    module_local,
                    export_name,
                }) => {
                    self.emit_live_reexport_getter(
                        module_local,
                        &export_name,
                        &exported_name,
                        span,
                        out,
                    );
                }
                Some(ScopeEntry::ImportedDefault { module_local }) => {
                    self.emit_live_reexport_getter(
                        module_local,
                        "default",
                        &exported_name,
                        span,
                        out,
                    );
                }
                _ => {
                    let val = self.lower_identifier_read(&local_name, span);
                    out.push(IrStmt::new(
                        IrStmtKind::ExportNamed {
                            name: exported_name,
                            value: val,
                        },
                        span,
                    ));
                }
            }
        }
        Ok(())
    }

    fn lower_export_from_declaration(
        &mut self,
        exp: &ExportFromDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        if exp.export_kind.is_type() {
            return Ok(());
        }
        let value_specs: Vec<&ExportSpecifier<'_>> = exp
            .specifiers
            .iter()
            .filter(|s| !s.export_kind.is_type())
            .collect();
        if value_specs.is_empty() {
            return Ok(());
        }
        let span = self.span_of(exp.span);
        let spec_str = js_str!(exp.source.value);
        let source = self.resolve_and_record(&spec_str, false)?;

        let mod_tmp = if let Some(&existing) = self.imported_mod_locals.get(&spec_str) {
            existing
        } else {
            let lid = self.cur_fn_mut().alloc_temp("reexp");
            out.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: lid,
                    init: Some(IrExpr::new(IrExprKind::Import(source), span)),
                    is_cell: false,
                },
                span,
            ));
            self.imported_mod_locals.insert(spec_str, lid);
            lid
        };

        for spec in value_specs {
            let src_name = module_export_name_str(&spec.local);
            let dst_name = module_export_name_str(&spec.exported);
            self.emit_live_reexport_getter(mod_tmp, &src_name, &dst_name, span, out);
        }
        Ok(())
    }

    /// Define a live ESM re-export getter on `ExportsObject`:
    /// `Object.defineProperty(ExportsObject, dst_name, { enumerable: true, configurable: true, get: () => mod[src_name] })`
    fn emit_live_reexport_getter(
        &mut self,
        mod_local: LocalId,
        src_name: &str,
        dst_name: &str,
        span: SpanInfo,
        out: &mut Vec<IrStmt>,
    ) {
        let getter_id = self.reserve_func_slot();
        let mut getter_builder = FuncBuilder::new(
            getter_id,
            format!("__fn_{}_reexp", getter_id.0),
            format!("get {dst_name}"),
            FunctionKind::Arrow,
            true,
            true,
            span,
        );
        let mod_is_cell = self.cur_fn().locals[mod_local.0 as usize].is_cell;
        let cap_id = getter_builder.ensure_capture(
            "__mod",
            sunbeam_ir::CaptureSource::ParentLocal(mod_local),
            mod_is_cell,
        );
        let mod_expr = if mod_is_cell {
            IrExpr::new(IrExprKind::CellCapture(cap_id), span)
        } else {
            IrExpr::new(IrExprKind::Capture(cap_id), span)
        };
        let ret_val = if src_name == "default" {
            make_default_interop_expr(mod_expr, span)
        } else {
            IrExpr::new(
                IrExprKind::Member {
                    object: Box::new(mod_expr),
                    property: Box::new(IrExpr::new(IrExprKind::String(src_name.to_string()), span)),
                },
                span,
            )
        };
        let getter_caps: Vec<_> = getter_builder.captures.iter().map(|c| c.source).collect();
        let getter_fn = getter_builder.finish(vec![IrStmt::new(
            IrStmtKind::Return(Some(ret_val)),
            span,
        )]);
        self.functions[getter_id.0 as usize] = Some(getter_fn);

        let getter_closure = IrExpr::new(
            IrExprKind::MakeClosure {
                func_id: getter_id,
                captures: getter_caps,
            },
            span,
        );
        let descriptor = IrExpr::new(
            IrExprKind::Object(vec![
                IrObjProp::KeyValue {
                    key: IrExpr::new(IrExprKind::String("enumerable".into()), span),
                    value: IrExpr::new(IrExprKind::Bool(true), span),
                },
                IrObjProp::KeyValue {
                    key: IrExpr::new(IrExprKind::String("configurable".into()), span),
                    value: IrExpr::new(IrExprKind::Bool(true), span),
                },
                IrObjProp::KeyValue {
                    key: IrExpr::new(IrExprKind::String("get".into()), span),
                    value: getter_closure,
                },
            ]),
            span,
        );
        let def_prop = IrExpr::new(
            IrExprKind::MethodCall {
                object: Box::new(IrExpr::new(IrExprKind::Global("Object".into()), span)),
                property: Box::new(IrExpr::new(
                    IrExprKind::String("defineProperty".into()),
                    span,
                )),
                args: vec![
                    IrCallArg::Expr(IrExpr::new(IrExprKind::ExportsObject, span)),
                    IrCallArg::Expr(IrExpr::new(IrExprKind::String(dst_name.to_string()), span)),
                    IrCallArg::Expr(descriptor),
                ],
            },
            span,
        );
        out.push(IrStmt::new(IrStmtKind::Expr(def_prop), span));
    }

    fn lower_export_default_declaration(
        &mut self,
        exp: &ExportDefaultDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(exp.span);
        match &exp.declaration {
            ExportDefaultDeclarationKind::FunctionDeclaration(func) => {
                if func.body.is_none() || func.declare {
                    return Ok(());
                }
                let js_name = func
                    .id
                    .as_ref()
                    .map(|i| i.name.to_string())
                    .unwrap_or_else(|| "default".to_string());
                let lid = func
                    .id
                    .as_ref()
                    .map(|id| self.cur_fn_mut().declare_hoisted(id.name.as_str()));
                let closure = self.lower_function(func, &js_name, None, false)?;
                if let Some(lid) = lid {
                    out.push(IrStmt::new(
                        IrStmtKind::VarDecl {
                            local: lid,
                            init: Some(closure),
                            is_cell: false,
                        },
                        span,
                    ));
                    out.push(IrStmt::new(
                        IrStmtKind::ExportDefault {
                            value: IrExpr::new(IrExprKind::Local(lid), span),
                        },
                        span,
                    ));
                } else {
                    out.push(IrStmt::new(
                        IrStmtKind::ExportDefault { value: closure },
                        span,
                    ));
                }
            }
            ExportDefaultDeclarationKind::ClassDeclaration(cls) => {
                if cls.declare {
                    return Ok(());
                }
                if let Some(id) = &cls.id {
                    self.lower_class_declaration(cls, out)?;
                    let val = self.lower_identifier_read(id.name.as_str(), span);
                    out.push(IrStmt::new(IrStmtKind::ExportDefault { value: val }, span));
                } else {
                    let cls_expr = self.lower_class(cls, "default")?;
                    out.push(IrStmt::new(
                        IrStmtKind::ExportDefault { value: cls_expr },
                        span,
                    ));
                }
            }
            ExportDefaultDeclarationKind::TSInterfaceDeclaration(_) => {}
            other => {
                if let Some(expr) = other.as_expression() {
                    let val = self.lower_expr(expr)?;
                    out.push(IrStmt::new(IrStmtKind::ExportDefault { value: val }, span));
                }
            }
        }
        Ok(())
    }

    fn lower_export_all_declaration(
        &mut self,
        exp: &ExportAllDeclaration<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        if exp.export_kind.is_type() {
            return Ok(());
        }
        let span = self.span_of(exp.span);
        let spec_str = js_str!(exp.source.value);
        let source = self.resolve_and_record(&spec_str, false)?;
        if let Some(exported) = &exp.exported {
            let name = module_export_name_str(exported);
            out.push(IrStmt::new(
                IrStmtKind::ExportNamed {
                    name,
                    value: IrExpr::new(IrExprKind::Import(source), span),
                },
                span,
            ));
        } else {
            out.push(IrStmt::new(IrStmtKind::ExportAll { source }, span));
        }
        Ok(())
    }

    // ========================================================================
    // Binding Patterns (Destructuring for var/let/const/params/catch)
    // ========================================================================

    fn lower_binding_pattern(
        &mut self,
        pattern: &BindingPattern<'_>,
        value: IrExpr,
        is_var: bool,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(pattern.span());
        match pattern {
            BindingPattern::BindingIdentifier(ident) => {
                let name = ident.name.as_str();
                if is_var {
                    let lid = self.cur_fn_mut().declare_hoisted(name);
                    self.register_module_export_names(name, lid);
                    if self.cur_fn().loop_depth > 0 {
                        self.cur_fn_mut().mark_mutated(lid);
                    } else {
                        self.cur_fn_mut().mark_initialized(lid);
                    }
                    out.push(IrStmt::new(
                        IrStmtKind::Expr(IrExpr::new(
                            IrExprKind::Assign {
                                target: IrAssignTarget::Local(lid),
                                value: Box::new(value),
                            },
                            span,
                        )),
                        span,
                    ));
                } else {
                    let lid = self.cur_fn_mut().declare_block(name);
                    self.register_module_export_names(name, lid);
                    self.cur_fn_mut().mark_initialized(lid);
                    if self.cur_fn().predeclared_locals.contains(&lid) {
                        out.push(IrStmt::new(
                            IrStmtKind::Expr(IrExpr::new(
                                IrExprKind::Assign {
                                    target: IrAssignTarget::Local(lid),
                                    value: Box::new(value),
                                },
                                span,
                            )),
                            span,
                        ));
                    } else {
                        out.push(IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: lid,
                                init: Some(value),
                                is_cell: false,
                            },
                            span,
                        ));
                    }
                }
            }
            BindingPattern::AssignmentPattern(ap) => {
                let tmp = self.cur_fn_mut().alloc_temp("def");
                out.push(IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: tmp,
                        init: Some(value),
                        is_cell: false,
                    },
                    span,
                ));
                let default_val = self.lower_expr(&ap.right)?;
                let resolved = IrExpr::new(
                    IrExprKind::Conditional {
                        cond: Box::new(IrExpr::new(
                            IrExprKind::Binary {
                                op: BinaryOp::StrictEq,
                                left: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                                right: Box::new(IrExpr::new(IrExprKind::Undefined, span)),
                            },
                            span,
                        )),
                        consequent: Box::new(default_val),
                        alternate: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                    },
                    span,
                );
                self.lower_binding_pattern(&ap.left, resolved, is_var, out)?;
            }
            BindingPattern::ObjectPattern(obj_pat) => {
                let src_tmp = self.cur_fn_mut().alloc_temp("obj");
                out.push(IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: src_tmp,
                        init: Some(value),
                        is_cell: false,
                    },
                    span,
                ));
                let mut excluded_keys = Vec::new();
                for prop in &obj_pat.properties {
                    let pspan = self.span_of(prop.span);
                    let key_expr = self.lower_property_key(&prop.key, pspan)?;
                    let key_val = if obj_pat.rest.is_some() && !is_pure_key(&key_expr) {
                        let ktmp = self.cur_fn_mut().alloc_temp("key");
                        out.push(IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: ktmp,
                                init: Some(key_expr),
                                is_cell: false,
                            },
                            pspan,
                        ));
                        excluded_keys.push(IrExpr::new(IrExprKind::Local(ktmp), pspan));
                        IrExpr::new(IrExprKind::Local(ktmp), pspan)
                    } else {
                        if obj_pat.rest.is_some() {
                            excluded_keys.push(key_expr.clone());
                        }
                        key_expr
                    };
                    let member = IrExpr::new(
                        IrExprKind::Member {
                            object: Box::new(IrExpr::new(IrExprKind::Local(src_tmp), pspan)),
                            property: Box::new(key_val),
                        },
                        pspan,
                    );
                    self.lower_binding_pattern(&prop.value, member, is_var, out)?;
                }
                if let Some(rest) = &obj_pat.rest {
                    let rest_expr = IrExpr::new(
                        IrExprKind::ObjectRest {
                            source: Box::new(IrExpr::new(IrExprKind::Local(src_tmp), span)),
                            excluded_keys,
                        },
                        self.span_of(rest.span),
                    );
                    self.lower_binding_pattern(&rest.argument, rest_expr, is_var, out)?;
                }
            }
            BindingPattern::ArrayPattern(arr_pat) => {
                self.lower_array_binding_pattern(arr_pat, value, is_var, out)?;
            }
        }
        Ok(())
    }

    fn lower_array_binding_pattern(
        &mut self,
        arr_pat: &ArrayPattern<'_>,
        value: IrExpr,
        is_var: bool,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(arr_pat.span);
        let elem_count = arr_pat.elements.len();

        if let Some(rest) = &arr_pat.rest {
            // Single-pass materialization via ArrayRest(iterable, 0) works for arrays, sets,
            // generators, strings, OTP tuples, and custom iterables without iterating twice.
            let arr_tmp = self.cur_fn_mut().alloc_temp("arr");
            out.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: arr_tmp,
                    init: Some(IrExpr::new(
                        IrExprKind::ArrayRest {
                            iterable: Box::new(value),
                            start_index: 0,
                        },
                        span,
                    )),
                    is_cell: false,
                },
                span,
            ));
            for (idx, elem) in arr_pat.elements.iter().enumerate() {
                if let Some(pat) = elem.as_binding_pattern() {
                    let item = IrExpr::new(
                        IrExprKind::Member {
                            object: Box::new(IrExpr::new(IrExprKind::Local(arr_tmp), span)),
                            property: Box::new(IrExpr::new(IrExprKind::Int(idx as i64), span)),
                        },
                        self.span_of(pat.span()),
                    );
                    self.lower_binding_pattern(pat, item, is_var, out)?;
                }
            }
            let rest_expr = IrExpr::new(
                IrExprKind::ArrayRest {
                    iterable: Box::new(IrExpr::new(IrExprKind::Local(arr_tmp), span)),
                    start_index: elem_count as u32,
                },
                self.span_of(rest.span),
            );
            self.lower_binding_pattern(&rest.argument, rest_expr, is_var, out)?;
        } else if elem_count == 0 {
            out.push(IrStmt::new(IrStmtKind::Expr(value), span));
        } else {
            // Lazy iterator destructuring via bounded ForOf: works for infinite generators,
            // Sets, Maps, OTP tuples, Strings, Arrays, and custom iterables!
            let mut slot_locals = Vec::with_capacity(elem_count);
            for _ in 0..elem_count {
                let slot = self.cur_fn_mut().alloc_temp("elem");
                out.push(IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: slot,
                        init: Some(IrExpr::new(IrExprKind::Undefined, span)),
                        is_cell: false,
                    },
                    span,
                ));
                slot_locals.push(slot);
            }
            let idx_local = self.cur_fn_mut().alloc_temp("didx");
            out.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: idx_local,
                    init: Some(IrExpr::new(IrExprKind::Int(0), span)),
                    is_cell: false,
                },
                span,
            ));
            let val_local = self.cur_fn_mut().alloc_temp("dval");
            let mut cases = Vec::with_capacity(elem_count);
            for (i, &slot) in slot_locals.iter().enumerate() {
                if arr_pat.elements[i].as_binding_pattern().is_some() {
                    cases.push(IrSwitchCase {
                        test: Some(IrExpr::new(IrExprKind::Int(i as i64), span)),
                        consequent: vec![
                            IrStmt::new(
                                IrStmtKind::Expr(IrExpr::new(
                                    IrExprKind::Assign {
                                        target: IrAssignTarget::Local(slot),
                                        value: Box::new(IrExpr::new(
                                            IrExprKind::Local(val_local),
                                            span,
                                        )),
                                    },
                                    span,
                                )),
                                span,
                            ),
                            IrStmt::new(IrStmtKind::Break(None), span),
                        ],
                    });
                }
            }
            let mut loop_body = Vec::new();
            if !cases.is_empty() {
                loop_body.push(IrStmt::new(
                    IrStmtKind::Switch {
                        label: None,
                        discriminant: IrExpr::new(IrExprKind::Local(idx_local), span),
                        cases,
                    },
                    span,
                ));
            }
            loop_body.push(IrStmt::new(
                IrStmtKind::Expr(IrExpr::new(
                    IrExprKind::Update {
                        op: UpdateOp::Increment,
                        prefix: true,
                        target: IrAssignTarget::Local(idx_local),
                    },
                    span,
                )),
                span,
            ));
            loop_body.push(IrStmt::new(
                IrStmtKind::If {
                    cond: IrExpr::new(
                        IrExprKind::Binary {
                            op: BinaryOp::Gte,
                            left: Box::new(IrExpr::new(IrExprKind::Local(idx_local), span)),
                            right: Box::new(IrExpr::new(IrExprKind::Int(elem_count as i64), span)),
                        },
                        span,
                    ),
                    then_branch: vec![IrStmt::new(IrStmtKind::Break(None), span)],
                    else_branch: Vec::new(),
                },
                span,
            ));
            out.push(IrStmt::new(
                IrStmtKind::ForOf {
                    label: None,
                    is_await: false,
                    target: IrAssignTarget::Local(val_local),
                    iterable: value,
                    body: loop_body,
                },
                span,
            ));
            for (i, elem) in arr_pat.elements.iter().enumerate() {
                if let Some(pat) = elem.as_binding_pattern() {
                    self.lower_binding_pattern(
                        pat,
                        IrExpr::new(IrExprKind::Local(slot_locals[i]), self.span_of(pat.span())),
                        is_var,
                        out,
                    )?;
                }
            }
        }
        Ok(())
    }

    // ========================================================================
    // Functions & Arrows
    // ========================================================================

    fn lower_function(
        &mut self,
        func: &Function<'_>,
        js_name: &str,
        kind_override: Option<FunctionKind>,
        bind_self_name: bool,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(func.span);
        let kind = kind_override.unwrap_or(match (func.r#async, func.generator) {
            (false, false) => FunctionKind::Regular,
            (true, false) => FunctionKind::Async,
            (false, true) => FunctionKind::Generator,
            (true, true) => FunctionKind::AsyncGenerator,
        });

        let func_id = self.reserve_func_slot();
        let beam_name = format!("__fn_{}", func_id.0);
        let parent_strict = self.cur_fn().is_strict;
        let has_use_strict = func.body.as_ref().is_some_and(|b| {
            b.directives
                .iter()
                .any(|d| d.directive.as_str() == "use strict")
        });

        let builder = FuncBuilder::new(
            func_id,
            beam_name,
            js_name.to_string(),
            kind,
            false,
            parent_strict || has_use_strict,
            span,
        );
        self.func_stack.push(builder);

        let mut body = Vec::new();

        // For named function expressions (`const f = function route(path) { ... }`),
        // ECMAScript §15.2.5 places the function's own name in a dedicated outer lexical
        // environment (`scopes[0]`) OUTSIDE the parameter/body scope (`scopes[1]`).
        // That way any parameter, `var`, `let`, `const`, `class`, or inner `function`
        // declaration with the same name cleanly shadows the NFE self-binding instead
        // of colliding with it (e.g. express@5 router/index.js `function route(path) { const route = ... }`).
        let self_bind_local = if bind_self_name {
            if let Some(id) = &func.id {
                let name = id.name.as_str();
                let lid = self.cur_fn_mut().declare_hoisted(name);
                self.cur_fn_mut().mark_initialized(lid);
                self.cur_fn_mut().enter_nfe_body_scope();
                Some(lid)
            } else {
                None
            }
        } else {
            None
        };

        self.lower_formal_params(&func.params, &mut body)?;

        if let Some(fn_body) = &func.body {
            let hoisted_fns = self.hoist_statements_predeclare(&fn_body.statements, false, &mut body);
            let has_param_defaults = func.params.items.iter().any(|p| p.initializer.is_some());
            if !hoisted_fns.is_empty() && !has_param_defaults {
                // Wave 18: Sink hoisted `FunctionDeclaration` creation past leading prefix
                // statements that never mention any hoisted function name (or `eval`/`with`).
                // This unboxes leading `const`/`let` locals (e.g. Express `router.handle`'s
                // `protohost`/`self`/`paramcalled`/`stack`/`parentParams`/`parentUrl`) and lets
                // early-return guards (e.g. `processParams` `if (!keys.length) return done()`)
                // skip hoisted closure allocation completely!
                let fn_names: HashSet<&str> = hoisted_fns
                    .iter()
                    .filter_map(|(f, _, _)| f.id.as_ref().map(|id| id.name.as_str()))
                    .collect();
                let mut sink_idx = 0usize;
                for (idx, s) in fn_body.statements.iter().enumerate() {
                    if matches!(s, Statement::FunctionDeclaration(_)) {
                        sink_idx = idx + 1;
                        continue;
                    }
                    if ast_stmt_mentions_any_ident(s, &fn_names) {
                        break;
                    }
                    sink_idx = idx + 1;
                }
                for s in &fn_body.statements[..sink_idx] {
                    if !matches!(s, Statement::FunctionDeclaration(_)) {
                        self.lower_stmt(s, None, &mut body)?;
                    }
                }
                self.emit_hoisted_fns(hoisted_fns, &mut body)?;
                for s in &fn_body.statements[sink_idx..] {
                    if !matches!(s, Statement::FunctionDeclaration(_)) {
                        self.lower_stmt(s, None, &mut body)?;
                    }
                }
            } else {
                self.emit_hoisted_fns(hoisted_fns, &mut body)?;
                for s in &fn_body.statements {
                    if !matches!(s, Statement::FunctionDeclaration(_)) {
                        self.lower_stmt(s, None, &mut body)?;
                    }
                }
            }
        }

        // If any nested arrow function captured `arguments`, materialize it at the top of `body`.
        if let Some(arg_lid) = self.cur_fn().arguments_local {
            body.insert(
                0,
                IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: arg_lid,
                        init: Some(IrExpr::new(IrExprKind::Arguments, span)),
                        is_cell: false,
                    },
                    span,
                ),
            );
        }

        let finished = self.func_stack.pop().unwrap();
        // Wave 18: Only emit the named function expression self-binding (`self_lid = MakeClosure`)
        // when the function body, parameter defaults, or a nested closure ACTUALLY references
        // `self_lid`! Eliminates dead per-call `make_fn_direct` allocations on every non-recursive
        // named function expression (`res.send = function send(...)`, `app.handle = function handle(...)`, etc.).
        if let Some(self_lid) = self_bind_local {
            let self_used = finished.captured_locals.contains(&self_lid)
                || finished
                    .params
                    .iter()
                    .any(|p| p.default.as_ref().is_some_and(|e| ir_expr_mentions_local(e, self_lid)))
                || ir_stmts_mention_local(&body, self_lid);
            if self_used {
                let self_caps: Vec<_> = finished
                    .captures
                    .iter()
                    .map(|c| sunbeam_ir::CaptureSource::ParentCapture(c.id))
                    .collect();
                body.insert(
                    0,
                    IrStmt::new(
                        IrStmtKind::Expr(IrExpr::new(
                            IrExprKind::Assign {
                                target: IrAssignTarget::Local(self_lid),
                                value: Box::new(IrExpr::new(
                                    IrExprKind::MakeClosure {
                                        func_id,
                                        captures: self_caps,
                                    },
                                    span,
                                )),
                            },
                            span,
                        )),
                        span,
                    ),
                );
            }
        }

        let parent_captures: Vec<_> = finished.captures.iter().map(|c| c.source).collect();
        let ir_func = finished.finish(body);
        self.functions[func_id.0 as usize] = Some(ir_func);

        Ok(IrExpr::new(
            IrExprKind::MakeClosure {
                func_id,
                captures: parent_captures,
            },
            span,
        ))
    }

    fn lower_arrow_function(
        &mut self,
        arrow: &ArrowFunctionExpression<'_>,
        js_name: &str,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(arrow.span);
        let kind = if arrow.r#async {
            FunctionKind::Async
        } else {
            FunctionKind::Arrow
        };

        let func_id = self.reserve_func_slot();
        let beam_name = format!("__fn_{}", func_id.0);
        let parent_strict = self.cur_fn().is_strict;
        let has_use_strict = match &arrow.body {
            ArrowFunctionBody::FunctionBody(fb) => fb
                .directives
                .iter()
                .any(|d| d.directive.as_str() == "use strict"),
            _ => false,
        };

        let builder = FuncBuilder::new(
            func_id,
            beam_name,
            js_name.to_string(),
            kind,
            true, // ALWAYS lexical `this` / `arguments` for both sync and async arrows!
            parent_strict || has_use_strict,
            span,
        );
        self.func_stack.push(builder);

        let mut body = Vec::new();
        self.lower_formal_params(&arrow.params, &mut body)?;

        match &arrow.body {
            ArrowFunctionBody::FunctionBody(fb) => {
                self.hoist_statements(&fb.statements, false, &mut body)?;
                for s in &fb.statements {
                    if !matches!(s, Statement::FunctionDeclaration(_)) {
                        self.lower_stmt(s, None, &mut body)?;
                    }
                }
            }
            other => {
                if let Some(expr) = other.as_expression() {
                    let val = self.lower_expr(expr)?;
                    body.push(IrStmt::new(IrStmtKind::Return(Some(val)), span));
                }
            }
        }

        let finished = self.func_stack.pop().unwrap();
        let parent_captures: Vec<_> = finished.captures.iter().map(|c| c.source).collect();
        let ir_func = finished.finish(body);
        self.functions[func_id.0 as usize] = Some(ir_func);

        Ok(IrExpr::new(
            IrExprKind::MakeClosure {
                func_id,
                captures: parent_captures,
            },
            span,
        ))
    }

    fn lower_formal_params(
        &mut self,
        params: &FormalParameters<'_>,
        body: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let mut arity = 0u32;
        let mut seen_default = false;

        for item in &params.items {
            let pspan = self.span_of(item.span);
            let default_expr = match &item.initializer {
                Some(init) => {
                    seen_default = true;
                    Some(self.lower_expr(init)?)
                }
                None => {
                    if !seen_default {
                        arity += 1;
                    }
                    None
                }
            };

            match &item.pattern {
                BindingPattern::BindingIdentifier(ident) => {
                    let name = ident.name.to_string();
                    let lid = self.cur_fn_mut().declare_hoisted(&name);
                    self.cur_fn_mut().mark_initialized(lid);
                    self.cur_fn_mut().params.push(IrParam {
                        local: lid,
                        name,
                        is_cell: false,
                        is_rest: false,
                        default: default_expr,
                    });
                }
                pattern => {
                    let tmp = self.cur_fn_mut().alloc_temp("param");
                    self.cur_fn_mut().params.push(IrParam {
                        local: tmp,
                        name: format!("__param_{}", tmp.0),
                        is_cell: false,
                        is_rest: false,
                        default: default_expr,
                    });
                    self.lower_binding_pattern(
                        pattern,
                        IrExpr::new(IrExprKind::Local(tmp), pspan),
                        false,
                        body,
                    )?;
                }
            }
        }

        if let Some(rest) = &params.rest {
            let rspan = self.span_of(rest.span);
            match &rest.rest.argument {
                BindingPattern::BindingIdentifier(ident) => {
                    let name = ident.name.to_string();
                    let lid = self.cur_fn_mut().declare_hoisted(&name);
                    self.cur_fn_mut().mark_initialized(lid);
                    self.cur_fn_mut().params.push(IrParam {
                        local: lid,
                        name,
                        is_cell: false,
                        is_rest: true,
                        default: None,
                    });
                }
                pattern => {
                    let tmp = self.cur_fn_mut().alloc_temp("rest");
                    self.cur_fn_mut().params.push(IrParam {
                        local: tmp,
                        name: format!("__rest_{}", tmp.0),
                        is_cell: false,
                        is_rest: true,
                        default: None,
                    });
                    self.lower_binding_pattern(
                        pattern,
                        IrExpr::new(IrExprKind::Local(tmp), rspan),
                        false,
                        body,
                    )?;
                }
            }
        }

        self.cur_fn_mut().arity = arity;
        Ok(())
    }

    // ========================================================================
    // Classes
    // ========================================================================

    fn lower_class_declaration(
        &mut self,
        cls: &Class<'_>,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(cls.span);
        let name = cls.id.as_ref().map(|i| i.name.to_string()).unwrap_or_default();
        let lid = if !name.is_empty() {
            let id = self.cur_fn_mut().declare_block(&name);
            self.register_module_export_names(&name, id);
            Some(id)
        } else {
            None
        };
        let cls_expr = self.lower_class(cls, &name)?;
        if let Some(lid) = lid {
            self.cur_fn_mut().mark_initialized(lid);
            if self.cur_fn().predeclared_locals.contains(&lid) {
                out.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::Assign {
                            target: IrAssignTarget::Local(lid),
                            value: Box::new(cls_expr),
                        },
                        span,
                    )),
                    span,
                ));
            } else {
                out.push(IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: lid,
                        init: Some(cls_expr),
                        is_cell: false,
                    },
                    span,
                ));
            }
        } else {
            out.push(IrStmt::new(IrStmtKind::Expr(cls_expr), span));
        }
        Ok(())
    }

    fn lower_class(&mut self, cls: &Class<'_>, fallback_name: &str) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(cls.span);
        let class_name = cls
            .id
            .as_ref()
            .map(|i| i.name.to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| fallback_name.to_string());

        self.class_counter += 1;
        let brand = format!(
            "{}#{}",
            if class_name.is_empty() {
                "Anonymous"
            } else {
                &class_name
            },
            self.class_counter
        );

        let mut pre_stmts = Vec::new();

        // Evaluate `extends` expression once into a hidden local so ctor/methods/arrows can capture it.
        let (super_class_expr, super_local) = if let Some(heritage) = &cls.heritage {
            let sc_expr = self.lower_expr(&heritage.expression)?;
            let depth = self.func_stack.len() - 1;
            let super_lid = self.cur_fn_mut().alloc_temp("super");
            self.cur_fn_mut().mark_initialized(super_lid);
            pre_stmts.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: super_lid,
                    init: Some(sc_expr),
                    is_cell: false,
                },
                span,
            ));
            (
                Some(Box::new(IrExpr::new(IrExprKind::Local(super_lid), span))),
                Some((depth, super_lid)),
            )
        } else {
            (None, None)
        };

        // Collect private method names so `obj.#m(args)` can bind `this` properly.
        let mut private_methods = HashSet::new();
        for elem in &cls.body.body {
            if let ClassElement::MethodDefinition(m) = elem
                && let PropertyKey::PrivateIdentifier(pi) = &m.key
            {
                private_methods.insert(pi.name.to_string());
            }
        }

        self.class_stack.push(ClassContext {
            brand: brand.clone(),
            super_local,
            private_methods,
        });

        // Partition class elements.
        let mut ctor_ast: Option<&MethodDefinition<'_>> = None;
        let mut instance_fields: Vec<&PropertyDefinition<'_>> = Vec::new();
        let mut instance_private_methods: Vec<&MethodDefinition<'_>> = Vec::new();
        let mut static_elements: Vec<&ClassElement<'_>> = Vec::new();
        let mut public_methods: Vec<&MethodDefinition<'_>> = Vec::new();
        let mut member_decorators: Vec<(IrExpr, bool, Vec<IrExpr>)> = Vec::new();

        for elem in &cls.body.body {
            match elem {
                ClassElement::MethodDefinition(m) => {
                    if m.r#type == MethodDefinitionType::TSAbstractMethodDefinition
                        || m.value.body.is_none()
                    {
                        continue;
                    }
                    if m.kind == MethodDefinitionKind::Constructor {
                        ctor_ast = Some(m);
                    } else if matches!(m.key, PropertyKey::PrivateIdentifier(_)) {
                        if m.r#static {
                            static_elements.push(elem);
                        } else {
                            instance_private_methods.push(m);
                        }
                    } else {
                        public_methods.push(m);
                    }
                }
                ClassElement::PropertyDefinition(p) => {
                    if p.declare || p.r#type == PropertyDefinitionType::TSAbstractPropertyDefinition
                    {
                        continue;
                    }
                    if p.r#static {
                        static_elements.push(elem);
                    } else {
                        instance_fields.push(p);
                    }
                }
                ClassElement::AccessorProperty(ap) => {
                    if ap.r#type == AccessorPropertyType::TSAbstractAccessorProperty {
                        continue;
                    }
                    if ap.r#static {
                        static_elements.push(elem);
                    }
                }
                ClassElement::StaticBlock(_) => {
                    static_elements.push(elem);
                }
                ClassElement::TSIndexSignature(_) => {}
            }
        }

        // Build constructor IrFunction.
        let (ctor_id, ctor_captures) = self.lower_class_constructor(
            &class_name,
            &brand,
            ctor_ast,
            &instance_fields,
            &instance_private_methods,
            &cls.body.body,
            super_local.is_some(),
            span,
        )?;

        // Build public methods/getters/setters.
        let mut members = Vec::new();
        for m in public_methods {
            let mspan = self.span_of(m.span);
            let key = self.lower_property_key(&m.key, mspan)?;
            let kind = match m.kind {
                MethodDefinitionKind::Get => ClassMemberKind::Getter,
                MethodDefinitionKind::Set => ClassMemberKind::Setter,
                _ => ClassMemberKind::Method,
            };
            let js_mname = property_key_name(&m.key).unwrap_or_default();
            let func_kind = match (m.value.r#async, m.value.generator) {
                (true, true) => FunctionKind::AsyncGenerator,
                (true, false) => FunctionKind::Async,
                (false, true) => FunctionKind::Generator,
                (false, false) => FunctionKind::Method,
            };
            let func_expr = self.lower_function(&m.value, &js_mname, Some(func_kind), false)?;
            if !m.decorators.is_empty() {
                let mut decs = Vec::new();
                for d in &m.decorators {
                    decs.push(self.lower_expr(&d.expression)?);
                }
                member_decorators.push((key.clone(), m.r#static, decs));
            }
            members.push(IrClassMember {
                key,
                kind,
                is_static: m.r#static,
                func: func_expr,
            });
        }

        // Build static initializer (static fields, static private fields/methods, static blocks).
        let has_static_work = static_elements.iter().any(|e| match e {
            ClassElement::StaticBlock(_) => true,
            ClassElement::PropertyDefinition(p) => p.r#static,
            ClassElement::MethodDefinition(m) => m.r#static,
            ClassElement::AccessorProperty(a) => a.r#static,
            ClassElement::TSIndexSignature(_) => false,
        });

        let (static_init, static_init_captures) = if has_static_work {
            let sid = self.reserve_func_slot();
            let sbuilder = FuncBuilder::new(
                sid,
                format!("__fn_{}_static", sid.0),
                String::new(),
                FunctionKind::Method,
                false,
                true,
                span,
            );
            self.func_stack.push(sbuilder);
            let mut sbody = Vec::new();
            // Bind the class's own identifier inside static field initializers & static blocks
            // to `this` so `class C { static a = 1; static b = C.a; }` never hits an uninitialized outer binding.
            if let Some(id) = &cls.id {
                let self_cls_lid = self.cur_fn_mut().declare_block(id.name.as_str());
                self.cur_fn_mut().mark_initialized(self_cls_lid);
                let this_expr = IrExpr::new(resolve_this(&mut self.func_stack), span);
                sbody.push(IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: self_cls_lid,
                        init: Some(this_expr),
                        is_cell: false,
                    },
                    span,
                ));
            }

            for elem in &static_elements {
                match elem {
                    ClassElement::PropertyDefinition(p) if p.r#static => {
                        let pspan = self.span_of(p.span);
                        let val = match &p.value {
                            Some(e) => self.lower_expr(e)?,
                            None => IrExpr::new(IrExprKind::Undefined, pspan),
                        };
                        if let PropertyKey::PrivateIdentifier(pi) = &p.key {
                            sbody.push(IrStmt::new(
                                IrStmtKind::Expr(IrExpr::new(
                                    IrExprKind::InitPrivate {
                                        object: Box::new(IrExpr::new(
                                            resolve_this(&mut self.func_stack),
                                            pspan,
                                        )),
                                        class_brand: brand.clone(),
                                        field: pi.name.to_string(),
                                        value: Box::new(val),
                                    },
                                    pspan,
                                )),
                                pspan,
                            ));
                        } else {
                            let key = self.lower_property_key(&p.key, pspan)?;
                            sbody.push(IrStmt::new(
                                IrStmtKind::Expr(IrExpr::new(
                                    IrExprKind::Assign {
                                        target: IrAssignTarget::Member {
                                            object: Box::new(IrExpr::new(
                                                resolve_this(&mut self.func_stack),
                                                pspan,
                                            )),
                                            property: Box::new(key),
                                        },
                                        value: Box::new(val),
                                    },
                                    pspan,
                                )),
                                pspan,
                            ));
                        }
                    }
                    ClassElement::MethodDefinition(m) if m.r#static => {
                        if let PropertyKey::PrivateIdentifier(pi) = &m.key {
                            let mspan = self.span_of(m.span);
                            let func_kind = match (m.value.r#async, m.value.generator) {
                                (true, true) => FunctionKind::AsyncGenerator,
                                (true, false) => FunctionKind::Async,
                                (false, true) => FunctionKind::Generator,
                                (false, false) => FunctionKind::Method,
                            };
                            let func_expr = self.lower_function(
                                &m.value,
                                pi.name.as_str(),
                                Some(func_kind),
                                false,
                            )?;
                            sbody.push(IrStmt::new(
                                IrStmtKind::Expr(IrExpr::new(
                                    IrExprKind::InitPrivate {
                                        object: Box::new(IrExpr::new(
                                            resolve_this(&mut self.func_stack),
                                            mspan,
                                        )),
                                        class_brand: brand.clone(),
                                        field: pi.name.to_string(),
                                        value: Box::new(func_expr),
                                    },
                                    mspan,
                                )),
                                mspan,
                            ));
                        }
                    }
                    ClassElement::AccessorProperty(a) if a.r#static => {
                        let aspan = self.span_of(a.span);
                        let key = self.lower_property_key(&a.key, aspan)?;
                        let val = match &a.value {
                            Some(e) => self.lower_expr(e)?,
                            None => IrExpr::new(IrExprKind::Undefined, aspan),
                        };
                        sbody.push(IrStmt::new(
                            IrStmtKind::Expr(IrExpr::new(
                                IrExprKind::Assign {
                                    target: IrAssignTarget::Member {
                                        object: Box::new(IrExpr::new(
                                            resolve_this(&mut self.func_stack),
                                            aspan,
                                        )),
                                        property: Box::new(key),
                                    },
                                    value: Box::new(val),
                                },
                                aspan,
                            )),
                            aspan,
                        ));
                    }
                    ClassElement::StaticBlock(sb) => {
                        self.cur_fn_mut().push_scope();
                        self.hoist_statements(&sb.body, false, &mut sbody)?;
                        for s in &sb.body {
                            if !matches!(s, Statement::FunctionDeclaration(_)) {
                                self.lower_stmt(s, None, &mut sbody)?;
                            }
                        }
                        self.cur_fn_mut().pop_scope();
                    }
                    _ => {}
                }
            }

            let finished = self.func_stack.pop().unwrap();
            let caps: Vec<_> = finished.captures.iter().map(|c| c.source).collect();
            self.functions[sid.0 as usize] = Some(finished.finish(sbody));
            (Some(sid), caps)
        } else {
            (None, Vec::new())
        };

        self.class_stack.pop();

        let class_expr = IrExpr::new(
            IrExprKind::Class {
                name: class_name,
                super_class: super_class_expr,
                ctor: ctor_id,
                ctor_captures,
                members,
                static_init,
                static_init_captures,
            },
            span,
        );

        // Apply class / member decorators if present.
        let has_decorators = !cls.decorators.is_empty() || !member_decorators.is_empty();
        if !has_decorators && pre_stmts.is_empty() {
            return Ok(class_expr);
        }

        if !has_decorators {
            return Ok(IrExpr::new(
                IrExprKind::BlockExpr {
                    stmts: pre_stmts,
                    result: Box::new(class_expr),
                },
                span,
            ));
        }

        let cls_tmp = self.cur_fn_mut().alloc_temp("cls");
        pre_stmts.push(IrStmt::new(
            IrStmtKind::VarDecl {
                local: cls_tmp,
                init: Some(class_expr),
                is_cell: false,
            },
            span,
        ));

        // Member decorators: dec(target, key, Object.getOwnPropertyDescriptor(target, key))
        for (key_expr, is_static, decs) in member_decorators {
            let target = if is_static {
                IrExpr::new(IrExprKind::Local(cls_tmp), span)
            } else {
                IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(IrExpr::new(IrExprKind::Local(cls_tmp), span)),
                        property: Box::new(IrExpr::new(
                            IrExprKind::String("prototype".into()),
                            span,
                        )),
                    },
                    span,
                )
            };
            for dec in decs.into_iter().rev() {
                let desc = IrExpr::new(
                    IrExprKind::MethodCall {
                        object: Box::new(IrExpr::new(IrExprKind::Global("Object".into()), span)),
                        property: Box::new(IrExpr::new(
                            IrExprKind::String("getOwnPropertyDescriptor".into()),
                            span,
                        )),
                        args: vec![
                            IrCallArg::Expr(target.clone()),
                            IrCallArg::Expr(key_expr.clone()),
                        ],
                    },
                    span,
                );
                let call = IrExpr::new(
                    IrExprKind::Call {
                        callee: Box::new(dec),
                        args: vec![
                            IrCallArg::Expr(target.clone()),
                            IrCallArg::Expr(key_expr.clone()),
                            IrCallArg::Expr(desc),
                        ],
                    },
                    span,
                );
                pre_stmts.push(IrStmt::new(IrStmtKind::Expr(call), span));
            }
        }

        // Class decorators applied bottom-to-top: cls = dec(cls) ?? cls
        for dec_node in cls.decorators.iter().rev() {
            let dec = self.lower_expr(&dec_node.expression)?;
            let res_tmp = self.cur_fn_mut().alloc_temp("dec_res");
            pre_stmts.push(IrStmt::new(
                IrStmtKind::VarDecl {
                    local: res_tmp,
                    init: Some(IrExpr::new(
                        IrExprKind::Call {
                            callee: Box::new(dec),
                            args: vec![IrCallArg::Expr(IrExpr::new(
                                IrExprKind::Local(cls_tmp),
                                span,
                            ))],
                        },
                        span,
                    )),
                    is_cell: false,
                },
                span,
            ));
            pre_stmts.push(IrStmt::new(
                IrStmtKind::If {
                    cond: IrExpr::new(
                        IrExprKind::Binary {
                            op: BinaryOp::StrictNeq,
                            left: Box::new(IrExpr::new(IrExprKind::Local(res_tmp), span)),
                            right: Box::new(IrExpr::new(IrExprKind::Undefined, span)),
                        },
                        span,
                    ),
                    then_branch: vec![IrStmt::new(
                        IrStmtKind::Expr(IrExpr::new(
                            IrExprKind::Assign {
                                target: IrAssignTarget::Local(cls_tmp),
                                value: Box::new(IrExpr::new(IrExprKind::Local(res_tmp), span)),
                            },
                            span,
                        )),
                        span,
                    )],
                    else_branch: Vec::new(),
                },
                span,
            ));
        }

        Ok(IrExpr::new(
            IrExprKind::BlockExpr {
                stmts: pre_stmts,
                result: Box::new(IrExpr::new(IrExprKind::Local(cls_tmp), span)),
            },
            span,
        ))
    }

    #[allow(clippy::too_many_arguments)]
    fn lower_class_constructor(
        &mut self,
        class_name: &str,
        brand: &str,
        ctor_ast: Option<&MethodDefinition<'_>>,
        instance_fields: &[&PropertyDefinition<'_>],
        instance_private_methods: &[&MethodDefinition<'_>],
        all_elements: &[ClassElement<'_>],
        is_derived: bool,
        span: SpanInfo,
    ) -> Result<(FuncId, Vec<sunbeam_ir::CaptureSource>), FrontendError> {
        let ctor_id = self.reserve_func_slot();
        let builder = FuncBuilder::new(
            ctor_id,
            format!("__fn_{}_ctor", ctor_id.0),
            class_name.to_string(),
            FunctionKind::ClassConstructor,
            false,
            true,
            span,
        );
        self.func_stack.push(builder);

        let mut body = Vec::new();

        // Helper to generate instance field + private method initialization statements.
        let mut field_init_stmts = Vec::new();
        for m in instance_private_methods {
            if let PropertyKey::PrivateIdentifier(pi) = &m.key {
                let mspan = self.span_of(m.span);
                let func_kind = match (m.value.r#async, m.value.generator) {
                    (true, true) => FunctionKind::AsyncGenerator,
                    (true, false) => FunctionKind::Async,
                    (false, true) => FunctionKind::Generator,
                    (false, false) => FunctionKind::Method,
                };
                let func_expr = self.lower_function(
                    &m.value,
                    pi.name.as_str(),
                    Some(func_kind),
                    false,
                )?;
                field_init_stmts.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::InitPrivate {
                            object: Box::new(IrExpr::new(
                                resolve_this(&mut self.func_stack),
                                mspan,
                            )),
                            class_brand: brand.to_string(),
                            field: pi.name.to_string(),
                            value: Box::new(func_expr),
                        },
                        mspan,
                    )),
                    mspan,
                ));
            }
        }
        for p in instance_fields {
            let pspan = self.span_of(p.span);
            let val = match &p.value {
                Some(e) => self.lower_expr(e)?,
                None => IrExpr::new(IrExprKind::Undefined, pspan),
            };
            if let PropertyKey::PrivateIdentifier(pi) = &p.key {
                field_init_stmts.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::InitPrivate {
                            object: Box::new(IrExpr::new(
                                resolve_this(&mut self.func_stack),
                                pspan,
                            )),
                            class_brand: brand.to_string(),
                            field: pi.name.to_string(),
                            value: Box::new(val),
                        },
                        pspan,
                    )),
                    pspan,
                ));
            } else {
                let key = self.lower_property_key(&p.key, pspan)?;
                field_init_stmts.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::Assign {
                            target: IrAssignTarget::Member {
                                object: Box::new(IrExpr::new(
                                    resolve_this(&mut self.func_stack),
                                    pspan,
                                )),
                                property: Box::new(key),
                            },
                            value: Box::new(val),
                        },
                        pspan,
                    )),
                    pspan,
                ));
            }
        }
        // Also handle non-static auto-accessor properties (`accessor x = 1;`).
        for elem in all_elements {
            if let ClassElement::AccessorProperty(ap) = elem
                && !ap.r#static
                && ap.r#type != AccessorPropertyType::TSAbstractAccessorProperty
            {
                let aspan = self.span_of(ap.span);
                let key = self.lower_property_key(&ap.key, aspan)?;
                let val = match &ap.value {
                    Some(e) => self.lower_expr(e)?,
                    None => IrExpr::new(IrExprKind::Undefined, aspan),
                };
                field_init_stmts.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::Assign {
                            target: IrAssignTarget::Member {
                                object: Box::new(IrExpr::new(
                                    resolve_this(&mut self.func_stack),
                                    aspan,
                                )),
                                property: Box::new(key),
                            },
                            value: Box::new(val),
                        },
                        aspan,
                    )),
                    aspan,
                ));
            }
        }

        if let Some(ctor) = ctor_ast {
            self.lower_formal_params(&ctor.value.params, &mut body)?;
            if !is_derived {
                body.extend(field_init_stmts);
                if let Some(fb) = &ctor.value.body {
                    self.hoist_statements(&fb.statements, false, &mut body)?;
                    for s in &fb.statements {
                        if !matches!(s, Statement::FunctionDeclaration(_)) {
                            self.lower_stmt(s, None, &mut body)?;
                        }
                    }
                }
            } else {
                // Derived class: inject instance field initializers immediately after `super(...)`.
                let mut user_stmts = Vec::new();
                if let Some(fb) = &ctor.value.body {
                    self.hoist_statements(&fb.statements, false, &mut user_stmts)?;
                    for s in &fb.statements {
                        if !matches!(s, Statement::FunctionDeclaration(_)) {
                            self.lower_stmt(s, None, &mut user_stmts)?;
                        }
                    }
                }
                if !field_init_stmts.is_empty() {
                    let inserted = inject_after_super_call(&mut user_stmts, &field_init_stmts);
                    if !inserted {
                        user_stmts.extend(field_init_stmts);
                    }
                }
                body.extend(user_stmts);
            }
        } else {
            // Synthesize default constructor.
            if is_derived {
                let args_lid = self.cur_fn_mut().alloc_temp("args");
                self.cur_fn_mut().params.push(IrParam {
                    local: args_lid,
                    name: "__args".to_string(),
                    is_cell: false,
                    is_rest: true,
                    default: None,
                });
                let super_expr = self.load_current_super(span);
                body.push(IrStmt::new(
                    IrStmtKind::Expr(IrExpr::new(
                        IrExprKind::SuperCall {
                            super_class: Box::new(super_expr),
                            args: vec![IrCallArg::Spread(IrExpr::new(
                                IrExprKind::Local(args_lid),
                                span,
                            ))],
                        },
                        span,
                    )),
                    span,
                ));
            }
            body.extend(field_init_stmts);
        }

        if let Some(arg_lid) = self.cur_fn().arguments_local {
            body.insert(
                0,
                IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: arg_lid,
                        init: Some(IrExpr::new(IrExprKind::Arguments, span)),
                        is_cell: false,
                    },
                    span,
                ),
            );
        }

        let finished = self.func_stack.pop().unwrap();
        let caps: Vec<_> = finished.captures.iter().map(|c| c.source).collect();
        self.functions[ctor_id.0 as usize] = Some(finished.finish(body));
        Ok((ctor_id, caps))
    }

    fn load_current_super(&mut self, span: SpanInfo) -> IrExpr {
        for ctx in self.class_stack.iter().rev() {
            if let Some((depth, lid)) = ctx.super_local {
                let kind = load_from_depth(&mut self.func_stack, depth, lid, "__super");
                return IrExpr::new(kind, span);
            }
        }
        IrExpr::new(IrExprKind::Undefined, span)
    }

    fn current_class_brand(&self) -> String {
        self.class_stack
            .last()
            .map(|c| c.brand.clone())
            .unwrap_or_else(|| "Class#0".to_string())
    }

    fn is_private_method(&self, field: &str) -> bool {
        self.class_stack
            .iter()
            .rev()
            .any(|c| c.private_methods.contains(field))
    }

    // ========================================================================
    // Expressions
    // ========================================================================

    fn lower_expr(&mut self, expr: &Expression<'_>) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(expr.span());
        match expr {
            Expression::BooleanLiteral(b) => Ok(IrExpr::new(IrExprKind::Bool(b.value), span)),
            Expression::NullLiteral(_) => Ok(IrExpr::new(IrExprKind::Null, span)),
            Expression::NumericLiteral(n) => Ok(lower_number(n.value, span)),
            Expression::BigIntLiteral(bi) => {
                Ok(IrExpr::new(IrExprKind::BigInt(bi.value.to_string()), span))
            }
            Expression::StringLiteral(s) => Ok(js_str_expr!(s.value, span)),
            Expression::RegExpLiteral(re) => Ok(IrExpr::new(
                IrExprKind::RegExp {
                    pattern: re.regex.pattern.text.to_string(),
                    flags: format_regexp_flags(re.regex.flags),
                },
                span,
            )),
            Expression::TemplateLiteral(tpl) => {
                let has_lone_surrogate = tpl
                    .quasis
                    .iter()
                    .any(|q| q.value.cooked.is_some_and(|c| c.as_str().is_none()));
                if has_lone_surrogate {
                    let mut parts: Vec<IrExpr> = Vec::with_capacity(tpl.quasis.len() + tpl.expressions.len());
                    for (idx, q) in tpl.quasis.iter().enumerate() {
                        let qspan = self.span_of(q.span);
                        let qexpr = match q.value.cooked {
                            Some(c) => js_str_expr!(c, qspan),
                            None => IrExpr::new(IrExprKind::String(q.value.raw.to_string()), qspan),
                        };
                        parts.push(qexpr);
                        if let Some(e) = tpl.expressions.get(idx) {
                            let val = self.lower_expr(e)?;
                            parts.push(IrExpr::new(
                                IrExprKind::TemplateLiteral {
                                    quasis: vec![String::new(), String::new()],
                                    exprs: vec![val],
                                },
                                self.span_of(e.span()),
                            ));
                        }
                    }
                    let mut iter = parts.into_iter();
                    let first = iter
                        .next()
                        .unwrap_or_else(|| IrExpr::new(IrExprKind::String(String::new()), span));
                    let combined = iter.fold(first, |acc, next| {
                        IrExpr::new(
                            IrExprKind::Binary {
                                op: BinaryOp::Add,
                                left: Box::new(acc),
                                right: Box::new(next),
                            },
                            span,
                        )
                    });
                    return Ok(combined);
                }
                let quasis = tpl
                    .quasis
                    .iter()
                    .map(|q| {
                        q.value
                            .cooked
                            .map(|v| js_str!(v))
                            .unwrap_or_else(|| q.value.raw.to_string())
                    })
                    .collect();
                let mut exprs = Vec::with_capacity(tpl.expressions.len());
                for e in &tpl.expressions {
                    exprs.push(self.lower_expr(e)?);
                }
                Ok(IrExpr::new(
                    IrExprKind::TemplateLiteral { quasis, exprs },
                    span,
                ))
            }
            Expression::TaggedTemplateExpression(tt) => self.lower_tagged_template(tt),
            Expression::Identifier(id) => Ok(self.lower_identifier_read(id.name.as_str(), span)),
            Expression::ThisExpression(_) => {
                Ok(IrExpr::new(resolve_this(&mut self.func_stack), span))
            }
            Expression::Super(_) => Ok(self.load_current_super(span)),
            Expression::NewTarget(_) => Ok(IrExpr::new(IrExprKind::NewTarget, span)),
            Expression::ImportMeta(_) => Ok(IrExpr::new(
                IrExprKind::Object(vec![
                    IrObjProp::KeyValue {
                        key: IrExpr::new(IrExprKind::String("url".into()), span),
                        value: IrExpr::new(IrExprKind::ImportMetaUrl, span),
                    },
                    IrObjProp::KeyValue {
                        key: IrExpr::new(IrExprKind::String("filename".into()), span),
                        value: IrExpr::new(IrExprKind::CjsFilename, span),
                    },
                    IrObjProp::KeyValue {
                        key: IrExpr::new(IrExprKind::String("dirname".into()), span),
                        value: IrExpr::new(IrExprKind::CjsDirname, span),
                    },
                ]),
                span,
            )),
            Expression::ArrayExpression(arr) => {
                let mut elems = Vec::with_capacity(arr.elements.len());
                for elem in &arr.elements {
                    match elem {
                        ArrayExpressionElement::Elision(_) => elems.push(IrArrayElem::Hole),
                        ArrayExpressionElement::SpreadElement(sp) => {
                            elems.push(IrArrayElem::Spread(self.lower_expr(&sp.argument)?));
                        }
                        other => {
                            if let Some(e) = other.as_expression() {
                                elems.push(IrArrayElem::Expr(self.lower_expr(e)?));
                            }
                        }
                    }
                }
                Ok(IrExpr::new(IrExprKind::Array(elems), span))
            }
            Expression::ObjectExpression(obj) => {
                let mut props = Vec::with_capacity(obj.properties.len());
                for prop in &obj.properties {
                    match prop {
                        ObjectPropertyKind::SpreadProperty(sp) => {
                            props.push(IrObjProp::Spread(self.lower_expr(&sp.argument)?));
                        }
                        ObjectPropertyKind::ObjectProperty(p) => {
                            let pspan = self.span_of(p.span);
                            let key = self.lower_property_key(&p.key, pspan)?;
                            let value = self.lower_expr(&p.value)?;
                            props.push(IrObjProp::KeyValue { key, value });
                        }
                        ObjectPropertyKind::MethodProperty(m) => {
                            let mspan = self.span_of(m.span);
                            let key = self.lower_property_key(&m.key, mspan)?;
                            let mname = property_key_name(&m.key).unwrap_or_default();
                            let fkind = match (m.value.r#async, m.value.generator) {
                                (true, true) => FunctionKind::AsyncGenerator,
                                (true, false) => FunctionKind::Async,
                                (false, true) => FunctionKind::Generator,
                                (false, false) => FunctionKind::Method,
                            };
                            let func =
                                self.lower_function(&m.value, &mname, Some(fkind), false)?;
                            match m.kind {
                                ObjectMethodKind::Method => {
                                    props.push(IrObjProp::KeyValue { key, value: func });
                                }
                                ObjectMethodKind::Get => {
                                    props.push(IrObjProp::Getter { key, func });
                                }
                                ObjectMethodKind::Set => {
                                    props.push(IrObjProp::Setter { key, func });
                                }
                            }
                        }
                    }
                }
                Ok(IrExpr::new(IrExprKind::Object(props), span))
            }
            Expression::StaticMemberExpression(sm) => {
                // `import.meta.url` / `.filename` / `.dirname`
                if matches!(unwrap_parens(&sm.object), Expression::ImportMeta(_)) {
                    match sm.property.name.as_str() {
                        "url" => return Ok(IrExpr::new(IrExprKind::ImportMetaUrl, span)),
                        "filename" => return Ok(IrExpr::new(IrExprKind::CjsFilename, span)),
                        "dirname" => return Ok(IrExpr::new(IrExprKind::CjsDirname, span)),
                        _ => {}
                    }
                }
                if matches!(unwrap_parens(&sm.object), Expression::Super(_)) {
                    let super_class = self.load_current_super(span);
                    return Ok(IrExpr::new(
                        IrExprKind::SuperMember {
                            super_class: Box::new(super_class),
                            property: Box::new(IrExpr::new(
                                IrExprKind::String(sm.property.name.to_string()),
                                span,
                            )),
                        },
                        span,
                    ));
                }
                let object = self.lower_expr(&sm.object)?;
                let property = IrExpr::new(IrExprKind::String(sm.property.name.to_string()), span);
                Ok(IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(object),
                        property: Box::new(property),
                    },
                    span,
                ))
            }
            Expression::ComputedMemberExpression(cm) => {
                if matches!(unwrap_parens(&cm.object), Expression::Super(_)) {
                    let super_class = self.load_current_super(span);
                    let property = self.lower_expr(&cm.expression)?;
                    return Ok(IrExpr::new(
                        IrExprKind::SuperMember {
                            super_class: Box::new(super_class),
                            property: Box::new(property),
                        },
                        span,
                    ));
                }
                let object = self.lower_expr(&cm.object)?;
                let property = self.lower_expr(&cm.expression)?;
                Ok(IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(object),
                        property: Box::new(property),
                    },
                    span,
                ))
            }
            Expression::PrivateFieldExpression(pf) => {
                let object = self.lower_expr(&pf.object)?;
                let brand = self.current_class_brand();
                Ok(IrExpr::new(
                    IrExprKind::PrivateMember {
                        object: Box::new(object),
                        class_brand: brand,
                        field: pf.field.name.to_string(),
                    },
                    span,
                ))
            }
            Expression::CallExpression(call) => self.lower_call_expression(call),
            Expression::NewExpression(ne) => {
                let callee = self.lower_expr(&ne.callee)?;
                let args = self.lower_arguments(&ne.arguments)?;
                Ok(IrExpr::new(
                    IrExprKind::New {
                        callee: Box::new(callee),
                        args,
                    },
                    span,
                ))
            }
            Expression::ImportExpression(imp) => {
                if let Expression::StringLiteral(s) = unwrap_parens(&imp.source) {
                    let spec = js_str!(s.value);
                    if let Ok(source) = self.resolve_and_record(&spec, false) {
                        // Wrap in async IIFE so synchronous import errors reject the Promise!
                        return self.make_static_dynamic_import(source, span);
                    }
                }
                let src = self.lower_expr(&imp.source)?;
                Ok(IrExpr::new(IrExprKind::DynamicImport(Box::new(src)), span))
            }
            Expression::ChainExpression(chain) => self.lower_chain_expression(chain),
            Expression::UnaryExpression(u) => self.lower_unary_expression(u),
            Expression::UpdateExpression(u) => self.lower_update_expression(u),
            Expression::BinaryExpression(b) => {
                let left = self.lower_expr(&b.left)?;
                let right = self.lower_expr(&b.right)?;
                Ok(IrExpr::new(
                    IrExprKind::Binary {
                        op: map_binary_op(b.operator),
                        left: Box::new(left),
                        right: Box::new(right),
                    },
                    span,
                ))
            }
            Expression::PrivateInExpression(pi) => {
                // `#field in obj`: check if private field is defined (best effort via try/catch).
                let obj = self.lower_expr(&pi.right)?;
                let brand = self.current_class_brand();
                let res_lid = self.cur_fn_mut().alloc_temp("priv_in");
                let stmts = vec![
                    IrStmt::new(
                        IrStmtKind::VarDecl {
                            local: res_lid,
                            init: Some(IrExpr::new(IrExprKind::Bool(false), span)),
                            is_cell: false,
                        },
                        span,
                    ),
                    IrStmt::new(
                        IrStmtKind::Try {
                            body: vec![
                                IrStmt::new(
                                    IrStmtKind::Expr(IrExpr::new(
                                        IrExprKind::PrivateMember {
                                            object: Box::new(obj),
                                            class_brand: brand,
                                            field: pi.left.name.to_string(),
                                        },
                                        span,
                                    )),
                                    span,
                                ),
                                IrStmt::new(
                                    IrStmtKind::Expr(IrExpr::new(
                                        IrExprKind::Assign {
                                            target: IrAssignTarget::Local(res_lid),
                                            value: Box::new(IrExpr::new(
                                                IrExprKind::Bool(true),
                                                span,
                                            )),
                                        },
                                        span,
                                    )),
                                    span,
                                ),
                            ],
                            catch: Some(IrCatchClause {
                                binding: None,
                                is_cell: false,
                                body: Vec::new(),
                            }),
                            finally: None,
                        },
                        span,
                    ),
                ];
                Ok(IrExpr::new(
                    IrExprKind::BlockExpr {
                        stmts,
                        result: Box::new(IrExpr::new(IrExprKind::Local(res_lid), span)),
                    },
                    span,
                ))
            }
            Expression::LogicalExpression(l) => {
                let left = self.lower_expr(&l.left)?;
                let right = self.lower_expr(&l.right)?;
                Ok(IrExpr::new(
                    IrExprKind::Logical {
                        op: map_logical_op(l.operator),
                        left: Box::new(left),
                        right: Box::new(right),
                    },
                    span,
                ))
            }
            Expression::ConditionalExpression(c) => {
                let cond = self.lower_expr(&c.test)?;
                let consequent = self.lower_expr(&c.consequent)?;
                let alternate = self.lower_expr(&c.alternate)?;
                Ok(IrExpr::new(
                    IrExprKind::Conditional {
                        cond: Box::new(cond),
                        consequent: Box::new(consequent),
                        alternate: Box::new(alternate),
                    },
                    span,
                ))
            }
            Expression::AssignmentExpression(a) => self.lower_assignment_expression(a),
            Expression::SequenceExpression(seq) => {
                let mut exprs = Vec::with_capacity(seq.expressions.len());
                for e in &seq.expressions {
                    exprs.push(self.lower_expr(e)?);
                }
                Ok(IrExpr::new(IrExprKind::Sequence(exprs), span))
            }
            Expression::FunctionExpression(f) => {
                let name = f.id.as_ref().map(|i| i.name.to_string()).unwrap_or_default();
                self.lower_function(f, &name, None, true)
            }
            Expression::ArrowFunctionExpression(a) => self.lower_arrow_function(a, ""),
            Expression::ClassExpression(cls) => {
                if let Some(id) = &cls.id {
                    let cls_name = id.name.as_str();
                    self.cur_fn_mut().push_scope();
                    let self_lid = self.cur_fn_mut().declare_block(cls_name);
                    let cls_expr = self.lower_class(cls, cls_name)?;
                    self.cur_fn_mut().mark_initialized(self_lid);
                    self.cur_fn_mut().pop_scope();
                    // Initialize cell to undefined first, then assign after class construction so
                    // closures inside methods capture the live cell rather than pre-init `undefined`.
                    Ok(IrExpr::new(
                        IrExprKind::BlockExpr {
                            stmts: vec![
                                IrStmt::new(
                                    IrStmtKind::VarDecl {
                                        local: self_lid,
                                        init: None,
                                        is_cell: false,
                                    },
                                    span,
                                ),
                                IrStmt::new(
                                    IrStmtKind::Expr(IrExpr::new(
                                        IrExprKind::Assign {
                                            target: IrAssignTarget::Local(self_lid),
                                            value: Box::new(cls_expr),
                                        },
                                        span,
                                    )),
                                    span,
                                ),
                            ],
                            result: Box::new(IrExpr::new(IrExprKind::Local(self_lid), span)),
                        },
                        span,
                    ))
                } else {
                    self.lower_class(cls, "")
                }
            }
            Expression::AwaitExpression(aw) => {
                let arg = self.lower_expr(&aw.argument)?;
                Ok(IrExpr::new(IrExprKind::Await(Box::new(arg)), span))
            }
            Expression::YieldExpression(y) => {
                let value = match &y.argument {
                    Some(e) => Some(Box::new(self.lower_expr(e)?)),
                    None => None,
                };
                Ok(IrExpr::new(
                    IrExprKind::Yield {
                        value,
                        delegate: y.delegate,
                    },
                    span,
                ))
            }
            Expression::ParenthesizedExpression(p) => self.lower_expr(&p.expression),
            // TypeScript wrapper expressions (in case any remain post-transform)
            Expression::TSAsExpression(e) => self.lower_expr(&e.expression),
            Expression::TSSatisfiesExpression(e) => self.lower_expr(&e.expression),
            Expression::TSTypeAssertion(e) => self.lower_expr(&e.expression),
            Expression::TSNonNullExpression(e) => self.lower_expr(&e.expression),
            Expression::TSInstantiationExpression(e) => self.lower_expr(&e.expression),
            // Fallback JSX lowering in case untransformed JSX arrives in a plain `.js` file
            Expression::JSXElement(el) => self.lower_jsx_element_fallback(el),
            Expression::JSXFragment(fr) => self.lower_jsx_fragment_fallback(fr),
            Expression::V8IntrinsicExpression(_) => Ok(IrExpr::new(IrExprKind::Undefined, span)),
        }
    }

    fn lower_identifier_read(&mut self, name: &str, span: SpanInfo) -> IrExpr {
        if name == "arguments" {
            // Check if explicitly shadowed by a local variable/parameter first.
            let shadowed = self
                .func_stack
                .iter()
                .rev()
                .any(|f| f.lookup_local("arguments").is_some());
            if !shadowed {
                return IrExpr::new(resolve_arguments(&mut self.func_stack), span);
            }
        }

        let res = resolve_name(&mut self.func_stack, name);
        self.binding_resolution_to_expr(res, span)
    }

    fn binding_resolution_to_expr(&self, res: BindingResolution, span: SpanInfo) -> IrExpr {
        match res {
            BindingResolution::Local { id, is_cell } => {
                if is_cell {
                    IrExpr::new(IrExprKind::CellLocal(id), span)
                } else {
                    IrExpr::new(IrExprKind::Local(id), span)
                }
            }
            BindingResolution::Capture { id, is_cell } => {
                if is_cell {
                    IrExpr::new(IrExprKind::CellCapture(id), span)
                } else {
                    IrExpr::new(IrExprKind::Capture(id), span)
                }
            }
            BindingResolution::ImportedNamed {
                module_binding,
                export_name,
            } => {
                let mod_expr = self.binding_resolution_to_expr(*module_binding, span);
                IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(mod_expr),
                        property: Box::new(IrExpr::new(IrExprKind::String(export_name), span)),
                    },
                    span,
                )
            }
            BindingResolution::ImportedDefault { module_binding } => {
                let mod_expr = self.binding_resolution_to_expr(*module_binding, span);
                make_default_interop_expr(mod_expr, span)
            }
            BindingResolution::Global(g) => match g.as_str() {
                "undefined" => IrExpr::new(IrExprKind::Undefined, span),
                "NaN" => IrExpr::new(IrExprKind::Float(f64::NAN), span),
                "Infinity" => IrExpr::new(IrExprKind::Float(f64::INFINITY), span),
                "module" if self.has_cjs_bindings() => IrExpr::new(IrExprKind::ModuleObject, span),
                "exports" if self.has_cjs_bindings() => {
                    IrExpr::new(IrExprKind::ExportsObject, span)
                }
                "require" if self.has_cjs_bindings() => {
                    IrExpr::new(IrExprKind::RequireFunction, span)
                }
                "__filename" if self.has_cjs_bindings() => {
                    IrExpr::new(IrExprKind::CjsFilename, span)
                }
                "__dirname" if self.has_cjs_bindings() => {
                    IrExpr::new(IrExprKind::CjsDirname, span)
                }
                _ => IrExpr::new(IrExprKind::Global(g), span),
            },
        }
    }

    fn lower_call_expression(&mut self, call: &CallExpression<'_>) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(call.span);
        let callee = unwrap_parens(&call.callee);

        // 1. `super(...args)`
        if matches!(callee, Expression::Super(_)) {
            let super_class = self.load_current_super(span);
            let args = self.lower_arguments(&call.arguments)?;
            return Ok(IrExpr::new(
                IrExprKind::SuperCall {
                    super_class: Box::new(super_class),
                    args,
                },
                span,
            ));
        }

        // 2. CommonJS `require(...)` when `require` is not locally shadowed.
        if let Expression::Identifier(id) = callee
            && id.name.as_str() == "require"
            && self.has_cjs_bindings()
            && matches!(
                resolve_name(&mut self.func_stack, "require"),
                BindingResolution::Global(_)
            )
            && call.arguments.len() == 1
        {
            if let Some(arg_expr) = call.arguments[0].as_expression() {
                if let Expression::StringLiteral(s) = unwrap_parens(arg_expr) {
                    let spec = js_str!(s.value);
                    // Resolve statically if possible; if unresolved (e.g. optional dep inside
                    // try/catch like `bufferutil`), omit from `require_map` so runtime
                    // `cjs_require` throws an Error with `code = "MODULE_NOT_FOUND"`.
                    if let Ok(resolved) = self.resolver.resolve_cjs(self.file_path, &spec) {
                        self.record_import(&resolved, false);
                        self.record_require_map(spec.clone(), resolved.source);
                    }
                    return Ok(IrExpr::new(
                        IrExprKind::Require(Box::new(IrExpr::new(
                            IrExprKind::String(spec),
                            span,
                        ))),
                        span,
                    ));
                }
                let dyn_arg = self.lower_expr(arg_expr)?;
                return Ok(IrExpr::new(IrExprKind::Require(Box::new(dyn_arg)), span));
            }
        }

        // 2b. CommonJS `require.resolve(...)` when `require` is not locally shadowed.
        if let Expression::StaticMemberExpression(sm) = callee
            && sm.property.name.as_str() == "resolve"
            && self.has_cjs_bindings()
            && let Expression::Identifier(id) = unwrap_parens(&sm.object)
            && id.name.as_str() == "require"
            && matches!(
                resolve_name(&mut self.func_stack, "require"),
                BindingResolution::Global(_)
            )
            && !call.arguments.is_empty()
        {
            if let Some(arg_expr) = call.arguments[0].as_expression() {
                if let Expression::StringLiteral(s) = unwrap_parens(arg_expr) {
                    let spec = js_str!(s.value);
                    if let Ok(resolved) = self.resolver.resolve_cjs(self.file_path, &spec) {
                        self.record_require_map(spec.clone(), resolved.source);
                    }
                    return Ok(IrExpr::new(
                        IrExprKind::RequireResolve(Box::new(IrExpr::new(
                            IrExprKind::String(spec),
                            span,
                        ))),
                        span,
                    ));
                }
                let dyn_arg = self.lower_expr(arg_expr)?;
                return Ok(IrExpr::new(
                    IrExprKind::RequireResolve(Box::new(dyn_arg)),
                    span,
                ));
            }
        }

        // 2c. ESM `createRequire(import.meta.url)` static dependency discovery:
        // When an ESM `.mjs` file binds `const require = createRequire(...)` (or `const req = ...`)
        // or invokes `createRequire(...)('./index.js')` directly, discover static string-literal
        // dependencies into `imports` & `require_map` while still emitting the normal JS Call.
        let is_local_require_call = match callee {
            Expression::Identifier(id) => {
                let name = id.name.as_str();
                name == "require" || self.create_require_bindings.contains(name)
            }
            other => is_create_require_call(other),
        };
        if is_local_require_call
            && call.arguments.len() == 1
            && let Some(arg_expr) = call.arguments[0].as_expression()
            && let Expression::StringLiteral(s) = unwrap_parens(arg_expr)
        {
            let spec = js_str!(s.value);
            if let Ok(resolved) = self.resolver.resolve_cjs(self.file_path, &spec) {
                self.record_import(&resolved, false);
                self.record_require_map(spec, resolved.source);
            }
        }
        // Similarly record `req.resolve('./foo')` for `createRequire` locals.
        if let Expression::StaticMemberExpression(sm) = callee
            && sm.property.name.as_str() == "resolve"
            && let Expression::Identifier(id) = unwrap_parens(&sm.object)
            && (id.name.as_str() == "require"
                || self.create_require_bindings.contains(id.name.as_str()))
            && !call.arguments.is_empty()
            && let Some(arg_expr) = call.arguments[0].as_expression()
            && let Expression::StringLiteral(s) = unwrap_parens(arg_expr)
        {
            let spec = js_str!(s.value);
            if let Ok(resolved) = self.resolver.resolve_cjs(self.file_path, &spec) {
                self.record_require_map(spec, resolved.source);
            }
        }

        // 3. `super.method(...)` / `super[expr](...)`
        if let Expression::StaticMemberExpression(sm) = callee
            && matches!(unwrap_parens(&sm.object), Expression::Super(_))
        {
            let super_class = self.load_current_super(span);
            let args = self.lower_arguments(&call.arguments)?;
            return Ok(IrExpr::new(
                IrExprKind::SuperMethodCall {
                    super_class: Box::new(super_class),
                    property: Box::new(IrExpr::new(
                        IrExprKind::String(sm.property.name.to_string()),
                        span,
                    )),
                    args,
                },
                span,
            ));
        }
        if let Expression::ComputedMemberExpression(cm) = callee
            && matches!(unwrap_parens(&cm.object), Expression::Super(_))
        {
            let super_class = self.load_current_super(span);
            let property = self.lower_expr(&cm.expression)?;
            let args = self.lower_arguments(&call.arguments)?;
            return Ok(IrExpr::new(
                IrExprKind::SuperMethodCall {
                    super_class: Box::new(super_class),
                    property: Box::new(property),
                    args,
                },
                span,
            ));
        }

        // 4. Method calls `obj.method(...)` / `obj[key](...)`
        if let Expression::StaticMemberExpression(sm) = callee {
            let object = self.lower_expr(&sm.object)?;
            let property = IrExpr::new(IrExprKind::String(sm.property.name.to_string()), span);
            let args = self.lower_arguments(&call.arguments)?;
            return Ok(IrExpr::new(
                IrExprKind::MethodCall {
                    object: Box::new(object),
                    property: Box::new(property),
                    args,
                },
                span,
            ));
        }
        if let Expression::ComputedMemberExpression(cm) = callee {
            let object = self.lower_expr(&cm.object)?;
            let property = self.lower_expr(&cm.expression)?;
            let args = self.lower_arguments(&call.arguments)?;
            return Ok(IrExpr::new(
                IrExprKind::MethodCall {
                    object: Box::new(object),
                    property: Box::new(property),
                    args,
                },
                span,
            ));
        }

        // 5. Private method call `obj.#method(...args)` -> `let __o = obj; __o.#method.call(__o, ...args)`
        if let Expression::PrivateFieldExpression(pf) = callee {
            let obj_expr = self.lower_expr(&pf.object)?;
            let brand = self.current_class_brand();
            let field = pf.field.name.to_string();
            let mut call_args = self.lower_arguments(&call.arguments)?;
            if self.is_private_method(&field) {
                let obj_tmp = self.cur_fn_mut().alloc_temp("priv_recv");
                let mut bound_args = Vec::with_capacity(call_args.len() + 1);
                bound_args.push(IrCallArg::Expr(IrExpr::new(
                    IrExprKind::Local(obj_tmp),
                    span,
                )));
                bound_args.append(&mut call_args);
                let result = IrExpr::new(
                    IrExprKind::MethodCall {
                        object: Box::new(IrExpr::new(
                            IrExprKind::PrivateMember {
                                object: Box::new(IrExpr::new(IrExprKind::Local(obj_tmp), span)),
                                class_brand: brand,
                                field,
                            },
                            span,
                        )),
                        property: Box::new(IrExpr::new(IrExprKind::String("call".into()), span)),
                        args: bound_args,
                    },
                    span,
                );
                return Ok(IrExpr::new(
                    IrExprKind::BlockExpr {
                        stmts: vec![IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: obj_tmp,
                                init: Some(obj_expr),
                                is_cell: false,
                            },
                            span,
                        )],
                        result: Box::new(result),
                    },
                    span,
                ));
            }
            return Ok(IrExpr::new(
                IrExprKind::Call {
                    callee: Box::new(IrExpr::new(
                        IrExprKind::PrivateMember {
                            object: Box::new(obj_expr),
                            class_brand: brand,
                            field,
                        },
                        span,
                    )),
                    args: call_args,
                },
                span,
            ));
        }

        // 6. Regular function call
        let callee_expr = self.lower_expr(callee)?;
        let args = self.lower_arguments(&call.arguments)?;
        Ok(IrExpr::new(
            IrExprKind::Call {
                callee: Box::new(callee_expr),
                args,
            },
            span,
        ))
    }

    fn make_static_dynamic_import(
        &mut self,
        source: ImportSource,
        span: SpanInfo,
    ) -> Result<IrExpr, FrontendError> {
        let fid = self.reserve_func_slot();
        let builder = FuncBuilder::new(
            fid,
            format!("__fn_{}_dynimp", fid.0),
            String::new(),
            FunctionKind::Async,
            true,
            true,
            span,
        );
        let body = vec![IrStmt::new(
            IrStmtKind::Return(Some(IrExpr::new(IrExprKind::Import(source), span))),
            span,
        )];
        self.functions[fid.0 as usize] = Some(builder.finish(body));
        Ok(IrExpr::new(
            IrExprKind::Call {
                callee: Box::new(IrExpr::new(
                    IrExprKind::MakeClosure {
                        func_id: fid,
                        captures: Vec::new(),
                    },
                    span,
                )),
                args: Vec::new(),
            },
            span,
        ))
    }

    fn lower_tagged_template(
        &mut self,
        tt: &TaggedTemplateExpression<'_>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(tt.span);
        let cooked = tt
            .quasi
            .quasis
            .iter()
            .map(|q| q.value.cooked.map(|v| js_str!(v)))
            .collect();
        let raw = tt
            .quasi
            .quasis
            .iter()
            .map(|q| q.value.raw.to_string())
            .collect();
        let mut exprs = Vec::with_capacity(tt.quasi.expressions.len());
        for e in &tt.quasi.expressions {
            exprs.push(self.lower_expr(e)?);
        }

        let tag_raw = unwrap_parens(&tt.tag);
        match tag_raw {
            Expression::StaticMemberExpression(sm) => {
                let obj_expr = self.lower_expr(&sm.object)?;
                let obj_tmp = self.cur_fn_mut().alloc_temp("tag_this");
                let tagged = IrExpr::new(
                    IrExprKind::TaggedTemplate {
                        tag: Box::new(IrExpr::new(
                            IrExprKind::Member {
                                object: Box::new(IrExpr::new(IrExprKind::Local(obj_tmp), span)),
                                property: Box::new(IrExpr::new(
                                    IrExprKind::String(sm.property.name.to_string()),
                                    span,
                                )),
                            },
                            span,
                        )),
                        this_expr: Some(Box::new(IrExpr::new(IrExprKind::Local(obj_tmp), span))),
                        cooked,
                        raw,
                        exprs,
                    },
                    span,
                );
                Ok(IrExpr::new(
                    IrExprKind::BlockExpr {
                        stmts: vec![IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: obj_tmp,
                                init: Some(obj_expr),
                                is_cell: false,
                            },
                            span,
                        )],
                        result: Box::new(tagged),
                    },
                    span,
                ))
            }
            Expression::ComputedMemberExpression(cm) => {
                let obj_expr = self.lower_expr(&cm.object)?;
                let prop_expr = self.lower_expr(&cm.expression)?;
                let obj_tmp = self.cur_fn_mut().alloc_temp("tag_this");
                let tagged = IrExpr::new(
                    IrExprKind::TaggedTemplate {
                        tag: Box::new(IrExpr::new(
                            IrExprKind::Member {
                                object: Box::new(IrExpr::new(IrExprKind::Local(obj_tmp), span)),
                                property: Box::new(prop_expr),
                            },
                            span,
                        )),
                        this_expr: Some(Box::new(IrExpr::new(IrExprKind::Local(obj_tmp), span))),
                        cooked,
                        raw,
                        exprs,
                    },
                    span,
                );
                Ok(IrExpr::new(
                    IrExprKind::BlockExpr {
                        stmts: vec![IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: obj_tmp,
                                init: Some(obj_expr),
                                is_cell: false,
                            },
                            span,
                        )],
                        result: Box::new(tagged),
                    },
                    span,
                ))
            }
            other => {
                let tag = self.lower_expr(other)?;
                Ok(IrExpr::new(
                    IrExprKind::TaggedTemplate {
                        tag: Box::new(tag),
                        this_expr: None,
                        cooked,
                        raw,
                        exprs,
                    },
                    span,
                ))
            }
        }
    }

    fn lower_chain_expression(
        &mut self,
        chain: &ChainExpression<'_>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(chain.span);
        let mut ops = Vec::new();
        let base = self.peel_chain_element(&chain.expression, &mut ops)?;
        ops.reverse();
        Ok(IrExpr::new(
            IrExprKind::OptionalChain {
                base: Box::new(base),
                chain: ops,
            },
            span,
        ))
    }

    fn peel_chain_element(
        &mut self,
        elem: &ChainElement<'_>,
        ops: &mut Vec<IrOptionalOp>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(elem.span());
        match elem {
            ChainElement::CallExpression(call) => {
                let args = self.lower_arguments(&call.arguments)?;
                ops.push(IrOptionalOp::Call {
                    args,
                    optional: call.optional,
                });
                self.peel_chain_expr(&call.callee, ops)
            }
            ChainElement::StaticMemberExpression(sm) => {
                ops.push(IrOptionalOp::Member {
                    property: IrExpr::new(IrExprKind::String(sm.property.name.to_string()), span),
                    optional: sm.optional,
                });
                self.peel_chain_expr(&sm.object, ops)
            }
            ChainElement::ComputedMemberExpression(cm) => {
                let property = self.lower_expr(&cm.expression)?;
                ops.push(IrOptionalOp::Member {
                    property,
                    optional: cm.optional,
                });
                self.peel_chain_expr(&cm.object, ops)
            }
            ChainElement::PrivateFieldExpression(pf) => {
                // Desugar `obj?.#field` into a BlockExpr as the base of remaining chain ops.
                let obj = self.lower_expr(&pf.object)?;
                let brand = self.current_class_brand();
                if pf.optional {
                    let tmp = self.cur_fn_mut().alloc_temp("opt_priv");
                    let cond = IrExpr::new(
                        IrExprKind::Logical {
                            op: LogicalOp::Or,
                            left: Box::new(IrExpr::new(
                                IrExprKind::Binary {
                                    op: BinaryOp::StrictEq,
                                    left: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                                    right: Box::new(IrExpr::new(IrExprKind::Null, span)),
                                },
                                span,
                            )),
                            right: Box::new(IrExpr::new(
                                IrExprKind::Binary {
                                    op: BinaryOp::StrictEq,
                                    left: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                                    right: Box::new(IrExpr::new(IrExprKind::Undefined, span)),
                                },
                                span,
                            )),
                        },
                        span,
                    );
                    let result = IrExpr::new(
                        IrExprKind::Conditional {
                            cond: Box::new(cond),
                            consequent: Box::new(IrExpr::new(IrExprKind::Undefined, span)),
                            alternate: Box::new(IrExpr::new(
                                IrExprKind::PrivateMember {
                                    object: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                                    class_brand: brand,
                                    field: pf.field.name.to_string(),
                                },
                                span,
                            )),
                        },
                        span,
                    );
                    Ok(IrExpr::new(
                        IrExprKind::BlockExpr {
                            stmts: vec![IrStmt::new(
                                IrStmtKind::VarDecl {
                                    local: tmp,
                                    init: Some(obj),
                                    is_cell: false,
                                },
                                span,
                            )],
                            result: Box::new(result),
                        },
                        span,
                    ))
                } else {
                    Ok(IrExpr::new(
                        IrExprKind::PrivateMember {
                            object: Box::new(obj),
                            class_brand: brand,
                            field: pf.field.name.to_string(),
                        },
                        span,
                    ))
                }
            }
            ChainElement::TSNonNullExpression(nn) => self.peel_chain_expr(&nn.expression, ops),
        }
    }

    fn peel_chain_expr(
        &mut self,
        expr: &Expression<'_>,
        ops: &mut Vec<IrOptionalOp>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(expr.span());
        match expr {
            Expression::StaticMemberExpression(sm) => {
                ops.push(IrOptionalOp::Member {
                    property: IrExpr::new(IrExprKind::String(sm.property.name.to_string()), span),
                    optional: sm.optional,
                });
                self.peel_chain_expr(&sm.object, ops)
            }
            Expression::ComputedMemberExpression(cm) => {
                let property = self.lower_expr(&cm.expression)?;
                ops.push(IrOptionalOp::Member {
                    property,
                    optional: cm.optional,
                });
                self.peel_chain_expr(&cm.object, ops)
            }
            Expression::CallExpression(call) => {
                let args = self.lower_arguments(&call.arguments)?;
                ops.push(IrOptionalOp::Call {
                    args,
                    optional: call.optional,
                });
                self.peel_chain_expr(&call.callee, ops)
            }
            Expression::TSNonNullExpression(nn) => self.peel_chain_expr(&nn.expression, ops),
            other => self.lower_expr(other),
        }
    }

    fn lower_unary_expression(
        &mut self,
        u: &UnaryExpression<'_>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(u.span);
        match u.operator {
            UnaryOperator::Delete => {
                let arg = unwrap_parens(&u.argument);
                match arg {
                    Expression::StaticMemberExpression(sm) => {
                        let object = self.lower_expr(&sm.object)?;
                        let property =
                            IrExpr::new(IrExprKind::String(sm.property.name.to_string()), span);
                        Ok(IrExpr::new(
                            IrExprKind::Delete {
                                object: Box::new(object),
                                property: Box::new(property),
                            },
                            span,
                        ))
                    }
                    Expression::ComputedMemberExpression(cm) => {
                        let object = self.lower_expr(&cm.object)?;
                        let property = self.lower_expr(&cm.expression)?;
                        Ok(IrExpr::new(
                            IrExprKind::Delete {
                                object: Box::new(object),
                                property: Box::new(property),
                            },
                            span,
                        ))
                    }
                    Expression::ChainExpression(chain) => {
                        // `delete a?.b`: evaluate base chain; if non-nullish delete final property, else true.
                        match &chain.expression {
                            ChainElement::StaticMemberExpression(sm) => {
                                let obj = self.lower_expr(&sm.object)?;
                                let tmp = self.cur_fn_mut().alloc_temp("del_opt");
                                let prop = IrExpr::new(
                                    IrExprKind::String(sm.property.name.to_string()),
                                    span,
                                );
                                Ok(make_nullish_delete(tmp, obj, prop, span))
                            }
                            ChainElement::ComputedMemberExpression(cm) => {
                                let obj = self.lower_expr(&cm.object)?;
                                let tmp = self.cur_fn_mut().alloc_temp("del_opt");
                                let prop = self.lower_expr(&cm.expression)?;
                                Ok(make_nullish_delete(tmp, obj, prop, span))
                            }
                            _ => {
                                let val = self.lower_chain_expression(chain)?;
                                Ok(IrExpr::new(
                                    IrExprKind::BlockExpr {
                                        stmts: vec![IrStmt::new(IrStmtKind::Expr(val), span)],
                                        result: Box::new(IrExpr::new(IrExprKind::Bool(true), span)),
                                    },
                                    span,
                                ))
                            }
                        }
                    }
                    other => {
                        let val = self.lower_expr(other)?;
                        Ok(IrExpr::new(
                            IrExprKind::BlockExpr {
                                stmts: vec![IrStmt::new(IrStmtKind::Expr(val), span)],
                                result: Box::new(IrExpr::new(IrExprKind::Bool(true), span)),
                            },
                            span,
                        ))
                    }
                }
            }
            UnaryOperator::Typeof => {
                if let Expression::Identifier(id) = unwrap_parens(&u.argument) {
                    let name = id.name.as_str();
                    let is_cjs_special = self.has_cjs_bindings()
                        && matches!(
                            name,
                            "module" | "exports" | "require" | "__filename" | "__dirname"
                        );
                    if name != "undefined"
                        && name != "arguments"
                        && !is_cjs_special
                        && matches!(
                            resolve_name(&mut self.func_stack, name),
                            BindingResolution::Global(_)
                        )
                    {
                        return Ok(IrExpr::new(
                            IrExprKind::TypeofGlobal(name.to_string()),
                            span,
                        ));
                    }
                }
                let operand = self.lower_expr(&u.argument)?;
                Ok(IrExpr::new(
                    IrExprKind::Unary {
                        op: UnaryOp::Typeof,
                        operand: Box::new(operand),
                    },
                    span,
                ))
            }
            op => {
                let ir_op = match op {
                    UnaryOperator::UnaryNegation => UnaryOp::Neg,
                    UnaryOperator::UnaryPlus => UnaryOp::Pos,
                    UnaryOperator::LogicalNot => UnaryOp::LogNot,
                    UnaryOperator::BitwiseNot => UnaryOp::BitNot,
                    UnaryOperator::Void => UnaryOp::Void,
                    UnaryOperator::Typeof | UnaryOperator::Delete => unreachable!(),
                };
                let operand = self.lower_expr(&u.argument)?;
                Ok(IrExpr::new(
                    IrExprKind::Unary {
                        op: ir_op,
                        operand: Box::new(operand),
                    },
                    span,
                ))
            }
        }
    }

    fn lower_update_expression(
        &mut self,
        u: &UpdateExpression<'_>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(u.span);
        let op = match u.operator {
            UpdateOperator::Increment => UpdateOp::Increment,
            UpdateOperator::Decrement => UpdateOp::Decrement,
        };
        let export_names = simple_target_export_names(&u.argument, &self.func_stack);
        let target = self.lower_simple_assign_target(&u.argument)?;
        let upd = IrExpr::new(
            IrExprKind::Update {
                op,
                prefix: u.prefix,
                target,
            },
            span,
        );
        if export_names.is_empty() {
            return Ok(upd);
        }
        // Sync updated exported variable back to module exports object while preserving prefix/postfix value!
        let ident_name = match &u.argument {
            SimpleAssignmentTarget::AssignmentTargetIdentifier(id) => id.name.as_str(),
            _ => return Ok(upd),
        };
        let ret_tmp = self.cur_fn_mut().alloc_temp("upd");
        let mut stmts = vec![IrStmt::new(
            IrStmtKind::VarDecl {
                local: ret_tmp,
                init: Some(upd),
                is_cell: false,
            },
            span,
        )];
        let current_val = self.lower_identifier_read(ident_name, span);
        for exp_name in export_names {
            stmts.push(IrStmt::new(
                IrStmtKind::ExportNamed {
                    name: exp_name,
                    value: current_val.clone(),
                },
                span,
            ));
        }
        Ok(IrExpr::new(
            IrExprKind::BlockExpr {
                stmts,
                result: Box::new(IrExpr::new(IrExprKind::Local(ret_tmp), span)),
            },
            span,
        ))
    }

    fn lower_assignment_expression(
        &mut self,
        a: &AssignmentExpression<'_>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(a.span);
        let value = self.lower_expr(&a.right)?;

        if a.operator == AssignmentOperator::Assign {
            return self.lower_assign_to_target(&a.left, value, span);
        }

        // Compound or logical assignment (`+=`, `&&=`, `||=`, `??=`, etc.)
        let simple = match a.left.as_simple_assignment_target() {
            Some(s) => s,
            None => {
                return Err(FrontendError::Lower(format!(
                    "{}:{}:{}: compound assignment requires simple assignment target",
                    self.file_path.display(),
                    span.line,
                    span.col
                )));
            }
        };
        let export_names = simple_target_export_names(simple, &self.func_stack);
        let target = self.lower_simple_assign_target(simple)?;
        let expr = match a.operator {
            AssignmentOperator::LogicalAnd => IrExpr::new(
                IrExprKind::LogicalAssign {
                    op: LogicalOp::And,
                    target,
                    value: Box::new(value),
                },
                span,
            ),
            AssignmentOperator::LogicalOr => IrExpr::new(
                IrExprKind::LogicalAssign {
                    op: LogicalOp::Or,
                    target,
                    value: Box::new(value),
                },
                span,
            ),
            AssignmentOperator::LogicalNullish => IrExpr::new(
                IrExprKind::LogicalAssign {
                    op: LogicalOp::NullishCoalesce,
                    target,
                    value: Box::new(value),
                },
                span,
            ),
            other => {
                let op = map_compound_assign_op(other);
                IrExpr::new(
                    IrExprKind::CompoundAssign {
                        op,
                        target,
                        value: Box::new(value),
                    },
                    span,
                )
            }
        };

        if export_names.is_empty() {
            Ok(expr)
        } else {
            Ok(self.wrap_export_sync(expr, export_names, span))
        }
    }

    fn lower_assign_to_target(
        &mut self,
        target: &AssignmentTarget<'_>,
        value: IrExpr,
        span: SpanInfo,
    ) -> Result<IrExpr, FrontendError> {
        if let Some(simple) = target.as_simple_assignment_target() {
            let export_names = simple_target_export_names(simple, &self.func_stack);
            let ir_target = self.lower_simple_assign_target(simple)?;
            let assign = IrExpr::new(
                IrExprKind::Assign {
                    target: ir_target,
                    value: Box::new(value),
                },
                span,
            );
            return if export_names.is_empty() {
                Ok(assign)
            } else {
                Ok(self.wrap_export_sync(assign, export_names, span))
            };
        }

        // Destructuring assignment (`[a, b] = [b, a]`, `({ x, y = 1 } = obj)`).
        // Must evaluate to the RHS value!
        let rhs_tmp = self.cur_fn_mut().alloc_temp("assign_rhs");
        let mut stmts = vec![IrStmt::new(
            IrStmtKind::VarDecl {
                local: rhs_tmp,
                init: Some(value),
                is_cell: false,
            },
            span,
        )];
        match target {
            AssignmentTarget::ArrayAssignmentTarget(arr) => {
                self.lower_array_assign_target(
                    arr,
                    IrExpr::new(IrExprKind::Local(rhs_tmp), span),
                    &mut stmts,
                )?;
            }
            AssignmentTarget::ObjectAssignmentTarget(obj) => {
                self.lower_object_assign_target(
                    obj,
                    IrExpr::new(IrExprKind::Local(rhs_tmp), span),
                    &mut stmts,
                )?;
            }
            _ => {}
        }
        Ok(IrExpr::new(
            IrExprKind::BlockExpr {
                stmts,
                result: Box::new(IrExpr::new(IrExprKind::Local(rhs_tmp), span)),
            },
            span,
        ))
    }

    fn lower_assign_target_maybe_default(
        &mut self,
        target: &AssignmentTargetMaybeDefault<'_>,
        value: IrExpr,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(target.span());
        match target {
            AssignmentTargetMaybeDefault::AssignmentTargetWithDefault(with_def) => {
                let tmp = self.cur_fn_mut().alloc_temp("adef");
                out.push(IrStmt::new(
                    IrStmtKind::VarDecl {
                        local: tmp,
                        init: Some(value),
                        is_cell: false,
                    },
                    span,
                ));
                let def_val = self.lower_expr(&with_def.init)?;
                let resolved = IrExpr::new(
                    IrExprKind::Conditional {
                        cond: Box::new(IrExpr::new(
                            IrExprKind::Binary {
                                op: BinaryOp::StrictEq,
                                left: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                                right: Box::new(IrExpr::new(IrExprKind::Undefined, span)),
                            },
                            span,
                        )),
                        consequent: Box::new(def_val),
                        alternate: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                    },
                    span,
                );
                let assign = self.lower_assign_to_target(&with_def.binding, resolved, span)?;
                out.push(IrStmt::new(IrStmtKind::Expr(assign), span));
            }
            other => {
                if let Some(at) = other.as_assignment_target() {
                    let assign = self.lower_assign_to_target(at, value, span)?;
                    out.push(IrStmt::new(IrStmtKind::Expr(assign), span));
                }
            }
        }
        Ok(())
    }

    fn lower_object_assign_target(
        &mut self,
        obj: &ObjectAssignmentTarget<'_>,
        src: IrExpr,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(obj.span);
        let src_tmp = self.cur_fn_mut().alloc_temp("aobj");
        out.push(IrStmt::new(
            IrStmtKind::VarDecl {
                local: src_tmp,
                init: Some(src),
                is_cell: false,
            },
            span,
        ));
        let mut excluded_keys = Vec::new();
        for prop in &obj.properties {
            match prop {
                AssignmentTargetProperty::AssignmentTargetPropertyIdentifier(pid) => {
                    let pspan = self.span_of(pid.span);
                    let key_str = pid.binding.name.to_string();
                    let key_expr = IrExpr::new(IrExprKind::String(key_str.clone()), pspan);
                    if obj.rest.is_some() {
                        excluded_keys.push(key_expr.clone());
                    }
                    let mut val = IrExpr::new(
                        IrExprKind::Member {
                            object: Box::new(IrExpr::new(IrExprKind::Local(src_tmp), pspan)),
                            property: Box::new(key_expr),
                        },
                        pspan,
                    );
                    if let Some(init) = &pid.init {
                        let tmp = self.cur_fn_mut().alloc_temp("apdef");
                        out.push(IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: tmp,
                                init: Some(val),
                                is_cell: false,
                            },
                            pspan,
                        ));
                        let def_val = self.lower_expr(init)?;
                        val = IrExpr::new(
                            IrExprKind::Conditional {
                                cond: Box::new(IrExpr::new(
                                    IrExprKind::Binary {
                                        op: BinaryOp::StrictEq,
                                        left: Box::new(IrExpr::new(IrExprKind::Local(tmp), pspan)),
                                        right: Box::new(IrExpr::new(IrExprKind::Undefined, pspan)),
                                    },
                                    pspan,
                                )),
                                consequent: Box::new(def_val),
                                alternate: Box::new(IrExpr::new(IrExprKind::Local(tmp), pspan)),
                            },
                            pspan,
                        );
                    }
                    let ir_target = self.resolve_identifier_assign_target(&key_str);
                    let export_names = find_export_names_for_local(&self.func_stack, &key_str);
                    let assign = IrExpr::new(
                        IrExprKind::Assign {
                            target: ir_target,
                            value: Box::new(val),
                        },
                        pspan,
                    );
                    let assign = if export_names.is_empty() {
                        assign
                    } else {
                        self.wrap_export_sync(assign, export_names, pspan)
                    };
                    out.push(IrStmt::new(IrStmtKind::Expr(assign), pspan));
                }
                AssignmentTargetProperty::AssignmentTargetPropertyProperty(pp) => {
                    let pspan = self.span_of(pp.span);
                    let key_expr = self.lower_property_key(&pp.name, pspan)?;
                    let key_val = if obj.rest.is_some() && !is_pure_key(&key_expr) {
                        let ktmp = self.cur_fn_mut().alloc_temp("akey");
                        out.push(IrStmt::new(
                            IrStmtKind::VarDecl {
                                local: ktmp,
                                init: Some(key_expr),
                                is_cell: false,
                            },
                            pspan,
                        ));
                        excluded_keys.push(IrExpr::new(IrExprKind::Local(ktmp), pspan));
                        IrExpr::new(IrExprKind::Local(ktmp), pspan)
                    } else {
                        if obj.rest.is_some() {
                            excluded_keys.push(key_expr.clone());
                        }
                        key_expr
                    };
                    let val = IrExpr::new(
                        IrExprKind::Member {
                            object: Box::new(IrExpr::new(IrExprKind::Local(src_tmp), pspan)),
                            property: Box::new(key_val),
                        },
                        pspan,
                    );
                    self.lower_assign_target_maybe_default(&pp.binding, val, out)?;
                }
            }
        }
        if let Some(rest) = &obj.rest {
            let rspan = self.span_of(rest.span);
            let rest_expr = IrExpr::new(
                IrExprKind::ObjectRest {
                    source: Box::new(IrExpr::new(IrExprKind::Local(src_tmp), rspan)),
                    excluded_keys,
                },
                rspan,
            );
            let assign = self.lower_assign_to_target(&rest.target, rest_expr, rspan)?;
            out.push(IrStmt::new(IrStmtKind::Expr(assign), rspan));
        }
        Ok(())
    }

    fn lower_array_assign_target(
        &mut self,
        arr: &ArrayAssignmentTarget<'_>,
        src: IrExpr,
        out: &mut Vec<IrStmt>,
    ) -> Result<(), FrontendError> {
        let span = self.span_of(arr.span);
        let elem_count = arr.elements.len();
        let arr_tmp = self.cur_fn_mut().alloc_temp("aarr");
        out.push(IrStmt::new(
            IrStmtKind::VarDecl {
                local: arr_tmp,
                init: Some(IrExpr::new(
                    IrExprKind::ArrayRest {
                        iterable: Box::new(src),
                        start_index: 0,
                    },
                    span,
                )),
                is_cell: false,
            },
            span,
        ));
        for (i, elem) in arr.elements.iter().enumerate() {
            if let Some(target_md) = elem.as_assignment_target_maybe_default() {
                let item = IrExpr::new(
                    IrExprKind::Member {
                        object: Box::new(IrExpr::new(IrExprKind::Local(arr_tmp), span)),
                        property: Box::new(IrExpr::new(IrExprKind::Int(i as i64), span)),
                    },
                    span,
                );
                self.lower_assign_target_maybe_default(target_md, item, out)?;
            }
        }
        if let Some(rest) = &arr.rest {
            let rspan = self.span_of(rest.span);
            let rest_expr = IrExpr::new(
                IrExprKind::ArrayRest {
                    iterable: Box::new(IrExpr::new(IrExprKind::Local(arr_tmp), rspan)),
                    start_index: elem_count as u32,
                },
                rspan,
            );
            let assign = self.lower_assign_to_target(&rest.target, rest_expr, rspan)?;
            out.push(IrStmt::new(IrStmtKind::Expr(assign), rspan));
        }
        Ok(())
    }

    fn lower_simple_assign_target(
        &mut self,
        target: &SimpleAssignmentTarget<'_>,
    ) -> Result<IrAssignTarget, FrontendError> {
        let span = self.span_of(target.span());
        match target {
            SimpleAssignmentTarget::AssignmentTargetIdentifier(id) => {
                Ok(self.resolve_identifier_assign_target(id.name.as_str()))
            }
            SimpleAssignmentTarget::StaticMemberExpression(sm) => {
                if matches!(unwrap_parens(&sm.object), Expression::Super(_)) {
                    let super_class = self.load_current_super(span);
                    return Ok(IrAssignTarget::SuperMember {
                        super_class: Box::new(super_class),
                        property: Box::new(IrExpr::new(
                            IrExprKind::String(sm.property.name.to_string()),
                            span,
                        )),
                    });
                }
                let object = self.lower_expr(&sm.object)?;
                let property = IrExpr::new(IrExprKind::String(sm.property.name.to_string()), span);
                Ok(IrAssignTarget::Member {
                    object: Box::new(object),
                    property: Box::new(property),
                })
            }
            SimpleAssignmentTarget::ComputedMemberExpression(cm) => {
                if matches!(unwrap_parens(&cm.object), Expression::Super(_)) {
                    let super_class = self.load_current_super(span);
                    let property = self.lower_expr(&cm.expression)?;
                    return Ok(IrAssignTarget::SuperMember {
                        super_class: Box::new(super_class),
                        property: Box::new(property),
                    });
                }
                let object = self.lower_expr(&cm.object)?;
                let property = self.lower_expr(&cm.expression)?;
                Ok(IrAssignTarget::Member {
                    object: Box::new(object),
                    property: Box::new(property),
                })
            }
            SimpleAssignmentTarget::PrivateFieldExpression(pf) => {
                let object = self.lower_expr(&pf.object)?;
                let brand = self.current_class_brand();
                Ok(IrAssignTarget::PrivateMember {
                    object: Box::new(object),
                    class_brand: brand,
                    field: pf.field.name.to_string(),
                })
            }
            SimpleAssignmentTarget::TSAsExpression(e) => self.lower_expr_as_assign_target(&e.expression),
            SimpleAssignmentTarget::TSSatisfiesExpression(e) => {
                self.lower_expr_as_assign_target(&e.expression)
            }
            SimpleAssignmentTarget::TSNonNullExpression(e) => {
                self.lower_expr_as_assign_target(&e.expression)
            }
            SimpleAssignmentTarget::TSTypeAssertion(e) => {
                self.lower_expr_as_assign_target(&e.expression)
            }
        }
    }

    fn lower_expr_as_assign_target(
        &mut self,
        expr: &Expression<'_>,
    ) -> Result<IrAssignTarget, FrontendError> {
        let span = self.span_of(expr.span());
        match unwrap_parens(expr) {
            Expression::Identifier(id) => Ok(self.resolve_identifier_assign_target(id.name.as_str())),
            Expression::StaticMemberExpression(sm) => Ok(IrAssignTarget::Member {
                object: Box::new(self.lower_expr(&sm.object)?),
                property: Box::new(IrExpr::new(
                    IrExprKind::String(sm.property.name.to_string()),
                    span,
                )),
            }),
            Expression::ComputedMemberExpression(cm) => Ok(IrAssignTarget::Member {
                object: Box::new(self.lower_expr(&cm.object)?),
                property: Box::new(self.lower_expr(&cm.expression)?),
            }),
            Expression::PrivateFieldExpression(pf) => Ok(IrAssignTarget::PrivateMember {
                object: Box::new(self.lower_expr(&pf.object)?),
                class_brand: self.current_class_brand(),
                field: pf.field.name.to_string(),
            }),
            Expression::TSAsExpression(e) => self.lower_expr_as_assign_target(&e.expression),
            Expression::TSNonNullExpression(e) => self.lower_expr_as_assign_target(&e.expression),
            Expression::TSSatisfiesExpression(e) => self.lower_expr_as_assign_target(&e.expression),
            Expression::TSTypeAssertion(e) => self.lower_expr_as_assign_target(&e.expression),
            _ => Ok(IrAssignTarget::Discard),
        }
    }

    fn resolve_identifier_assign_target(&mut self, name: &str) -> IrAssignTarget {
        match resolve_name_for_write(&mut self.func_stack, name) {
            BindingResolution::Local { id, is_cell } => {
                if is_cell {
                    IrAssignTarget::CellLocal(id)
                } else {
                    IrAssignTarget::Local(id)
                }
            }
            BindingResolution::Capture { id, is_cell } => {
                if is_cell {
                    IrAssignTarget::CellCapture(id)
                } else {
                    IrAssignTarget::Capture(id)
                }
            }
            BindingResolution::Global(g) => IrAssignTarget::Global(g),
            BindingResolution::ImportedNamed { .. }
            | BindingResolution::ImportedDefault { .. } => IrAssignTarget::Discard,
        }
    }

    fn wrap_export_sync(
        &mut self,
        assign_expr: IrExpr,
        export_names: Vec<String>,
        span: SpanInfo,
    ) -> IrExpr {
        let tmp = self.cur_fn_mut().alloc_temp("exp_sync");
        let mut stmts = vec![IrStmt::new(
            IrStmtKind::VarDecl {
                local: tmp,
                init: Some(assign_expr),
                is_cell: false,
            },
            span,
        )];
        for name in export_names {
            stmts.push(IrStmt::new(
                IrStmtKind::ExportNamed {
                    name,
                    value: IrExpr::new(IrExprKind::Local(tmp), span),
                },
                span,
            ));
        }
        IrExpr::new(
            IrExprKind::BlockExpr {
                stmts,
                result: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
            },
            span,
        )
    }

    // ========================================================================
    // Helpers (PropertyKey, Arguments, Fallback JSX)
    // ========================================================================

    fn lower_property_key(
        &mut self,
        key: &PropertyKey<'_>,
        span: SpanInfo,
    ) -> Result<IrExpr, FrontendError> {
        match key {
            PropertyKey::StaticIdentifier(id) => {
                Ok(IrExpr::new(IrExprKind::String(id.name.to_string()), span))
            }
            PropertyKey::StaticStringLiteral(s) => Ok(js_str_expr!(s.value, span)),
            PropertyKey::StaticNumericLiteral(n) => Ok(lower_number(n.value, span)),
            PropertyKey::StaticBigIntLiteral(bi) => {
                Ok(IrExpr::new(IrExprKind::BigInt(bi.value.to_string()), span))
            }
            PropertyKey::PrivateIdentifier(pi) => {
                Ok(IrExpr::new(IrExprKind::String(format!("#{}", pi.name)), span))
            }
            other => {
                if let Some(e) = other.as_expression() {
                    self.lower_expr(e)
                } else {
                    Ok(IrExpr::new(IrExprKind::Undefined, span))
                }
            }
        }
    }

    fn lower_arguments(&mut self, args: &[Argument<'_>]) -> Result<Vec<IrCallArg>, FrontendError> {
        let mut out = Vec::with_capacity(args.len());
        for arg in args {
            match arg {
                Argument::SpreadElement(sp) => {
                    out.push(IrCallArg::Spread(self.lower_expr(&sp.argument)?));
                }
                other => {
                    if let Some(e) = other.as_expression() {
                        out.push(IrCallArg::Expr(self.lower_expr(e)?));
                    }
                }
            }
        }
        Ok(out)
    }

    fn lower_jsx_element_fallback(&mut self, el: &JSXElement<'_>) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(el.span);
        let tag = self.lower_jsx_element_name(&el.opening_element.name, span);
        let props = if el.opening_element.attributes.is_empty() {
            IrExpr::new(IrExprKind::Null, span)
        } else {
            let mut obj_props = Vec::new();
            for attr in &el.opening_element.attributes {
                match attr {
                    JSXAttributeItem::SpreadAttribute(sp) => {
                        obj_props.push(IrObjProp::Spread(self.lower_expr(&sp.argument)?));
                    }
                    JSXAttributeItem::Attribute(a) => {
                        let key = match &a.name {
                            JSXAttributeName::Identifier(id) => id.name.to_string(),
                            JSXAttributeName::NamespacedName(ns) => {
                                format!("{}:{}", ns.namespace.name, ns.name.name)
                            }
                        };
                        let val = match &a.value {
                            None => IrExpr::new(IrExprKind::Bool(true), span),
                            Some(JSXAttributeValue::StringLiteral(s)) => {
                                IrExpr::new(IrExprKind::String(js_str!(s.value)), span)
                            }
                            Some(JSXAttributeValue::ExpressionContainer(ec)) => {
                                match &ec.expression {
                                    JSXExpression::EmptyExpression(_) => {
                                        IrExpr::new(IrExprKind::Undefined, span)
                                    }
                                    other => {
                                        if let Some(e) = other.as_expression() {
                                            self.lower_expr(e)?
                                        } else {
                                            IrExpr::new(IrExprKind::Undefined, span)
                                        }
                                    }
                                }
                            }
                            Some(JSXAttributeValue::Element(child)) => {
                                self.lower_jsx_element_fallback(child)?
                            }
                            Some(JSXAttributeValue::Fragment(frag)) => {
                                self.lower_jsx_fragment_fallback(frag)?
                            }
                        };
                        obj_props.push(IrObjProp::KeyValue {
                            key: IrExpr::new(IrExprKind::String(key), span),
                            value: val,
                        });
                    }
                }
            }
            IrExpr::new(IrExprKind::Object(obj_props), span)
        };

        let mut args = vec![IrCallArg::Expr(tag), IrCallArg::Expr(props)];
        for child in &el.children {
            if let Some(c) = self.lower_jsx_child_fallback(child)? {
                args.push(c);
            }
        }
        Ok(IrExpr::new(
            IrExprKind::MethodCall {
                object: Box::new(self.lower_identifier_read("React", span)),
                property: Box::new(IrExpr::new(
                    IrExprKind::String("createElement".into()),
                    span,
                )),
                args,
            },
            span,
        ))
    }

    fn lower_jsx_fragment_fallback(
        &mut self,
        fr: &JSXFragment<'_>,
    ) -> Result<IrExpr, FrontendError> {
        let span = self.span_of(fr.span);
        let frag_tag = IrExpr::new(
            IrExprKind::Member {
                object: Box::new(self.lower_identifier_read("React", span)),
                property: Box::new(IrExpr::new(IrExprKind::String("Fragment".into()), span)),
            },
            span,
        );
        let mut args = vec![
            IrCallArg::Expr(frag_tag),
            IrCallArg::Expr(IrExpr::new(IrExprKind::Null, span)),
        ];
        for child in &fr.children {
            if let Some(c) = self.lower_jsx_child_fallback(child)? {
                args.push(c);
            }
        }
        Ok(IrExpr::new(
            IrExprKind::MethodCall {
                object: Box::new(self.lower_identifier_read("React", span)),
                property: Box::new(IrExpr::new(
                    IrExprKind::String("createElement".into()),
                    span,
                )),
                args,
            },
            span,
        ))
    }

    fn lower_jsx_child_fallback(
        &mut self,
        child: &JSXChild<'_>,
    ) -> Result<Option<IrCallArg>, FrontendError> {
        let span = self.span_of(child.span());
        match child {
            JSXChild::Text(t) => {
                let s = t.value.to_string();
                if s.trim().is_empty() && s.contains('\n') {
                    Ok(None)
                } else {
                    Ok(Some(IrCallArg::Expr(IrExpr::new(
                        IrExprKind::String(s),
                        span,
                    ))))
                }
            }
            JSXChild::Element(el) => Ok(Some(IrCallArg::Expr(self.lower_jsx_element_fallback(el)?))),
            JSXChild::Fragment(fr) => {
                Ok(Some(IrCallArg::Expr(self.lower_jsx_fragment_fallback(fr)?)))
            }
            JSXChild::ExpressionContainer(ec) => match &ec.expression {
                JSXExpression::EmptyExpression(_) => Ok(None),
                other => {
                    if let Some(e) = other.as_expression() {
                        Ok(Some(IrCallArg::Expr(self.lower_expr(e)?)))
                    } else {
                        Ok(None)
                    }
                }
            },
            JSXChild::Spread(sp) => Ok(Some(IrCallArg::Spread(self.lower_expr(&sp.expression)?))),
        }
    }

    fn lower_jsx_element_name(&mut self, name: &JSXElementName<'_>, span: SpanInfo) -> IrExpr {
        match name {
            JSXElementName::Identifier(id) => {
                let s = id.name.as_str();
                if s.starts_with(|c: char| c.is_ascii_lowercase()) {
                    IrExpr::new(IrExprKind::String(s.to_string()), span)
                } else {
                    self.lower_identifier_read(s, span)
                }
            }
            JSXElementName::IdentifierReference(id) => {
                self.lower_identifier_read(id.name.as_str(), span)
            }
            JSXElementName::NamespacedName(ns) => IrExpr::new(
                IrExprKind::String(format!("{}:{}", ns.namespace.name, ns.name.name)),
                span,
            ),
            JSXElementName::MemberExpression(me) => self.lower_jsx_member_expr(me, span),
            JSXElementName::ThisExpression(_) => {
                IrExpr::new(resolve_this(&mut self.func_stack), span)
            }
        }
    }

    fn lower_jsx_member_expr(&mut self, me: &JSXMemberExpression<'_>, span: SpanInfo) -> IrExpr {
        let obj = match &me.object {
            JSXMemberExpressionObject::IdentifierReference(id) => {
                self.lower_identifier_read(id.name.as_str(), span)
            }
            JSXMemberExpressionObject::MemberExpression(inner) => {
                self.lower_jsx_member_expr(inner, span)
            }
            JSXMemberExpressionObject::ThisExpression(_) => {
                IrExpr::new(resolve_this(&mut self.func_stack), span)
            }
        };
        IrExpr::new(
            IrExprKind::Member {
                object: Box::new(obj),
                property: Box::new(IrExpr::new(
                    IrExprKind::String(me.property.name.to_string()),
                    span,
                )),
            },
            span,
        )
    }
}

// ============================================================================
// Pure utility functions
// ============================================================================

fn lower_utf16_units_expr(units: &[u16], span: SpanInfo) -> IrExpr {
    if units.len() <= 64 {
        return make_from_char_code_call(units, span);
    }
    // Split long strings into valid UTF-8 runs and lone-surrogate `String.fromCharCode(...)` chunks.
    let mut parts: Vec<IrExpr> = Vec::new();
    let mut valid_buf = String::new();
    let mut i = 0;
    while i < units.len() {
        let u = units[i];
        if (0xD800..=0xDBFF).contains(&u)
            && i + 1 < units.len()
            && (0xDC00..=0xDFFF).contains(&units[i + 1])
        {
            let hi = (u as u32) - 0xD800;
            let lo = (units[i + 1] as u32) - 0xDC00;
            if let Some(ch) = char::from_u32(0x10000 + ((hi << 10) | lo)) {
                valid_buf.push(ch);
            }
            i += 2;
        } else if (0xD800..=0xDFFF).contains(&u) {
            if !valid_buf.is_empty() {
                parts.push(IrExpr::new(
                    IrExprKind::String(std::mem::take(&mut valid_buf)),
                    span,
                ));
            }
            let start = i;
            while i < units.len() && (0xD800..=0xDFFF).contains(&units[i]) {
                i += 1;
            }
            parts.push(make_from_char_code_call(&units[start..i], span));
        } else {
            if let Some(ch) = char::from_u32(u as u32) {
                valid_buf.push(ch);
            }
            i += 1;
        }
    }
    if !valid_buf.is_empty() {
        parts.push(IrExpr::new(IrExprKind::String(valid_buf), span));
    }
    let mut iter = parts.into_iter();
    let first = iter
        .next()
        .unwrap_or_else(|| IrExpr::new(IrExprKind::String(String::new()), span));
    iter.fold(first, |acc, next| {
        IrExpr::new(
            IrExprKind::Binary {
                op: BinaryOp::Add,
                left: Box::new(acc),
                right: Box::new(next),
            },
            span,
        )
    })
}

fn make_from_char_code_call(units: &[u16], span: SpanInfo) -> IrExpr {
    let args = units
        .iter()
        .map(|&u| IrCallArg::Expr(IrExpr::new(IrExprKind::Int(u as i64), span)))
        .collect();
    IrExpr::new(
        IrExprKind::MethodCall {
            object: Box::new(IrExpr::new(IrExprKind::Global("String".into()), span)),
            property: Box::new(IrExpr::new(IrExprKind::String("fromCharCode".into()), span)),
            args,
        },
        span,
    )
}

fn module_export_name_str(name: &ModuleExportName<'_>) -> String {
    match name {
        ModuleExportName::IdentifierName(id) => id.name.to_string(),
        ModuleExportName::IdentifierReference(id) => id.name.to_string(),
        ModuleExportName::StringLiteral(s) => js_str!(s.value),
    }
}

fn property_key_name(key: &PropertyKey<'_>) -> Option<String> {
    match key {
        PropertyKey::StaticIdentifier(id) => Some(id.name.to_string()),
        PropertyKey::StaticStringLiteral(s) => Some(js_str!(s.value)),
        PropertyKey::PrivateIdentifier(pi) => Some(format!("#{}", pi.name)),
        _ => None,
    }
}

fn is_pure_key(expr: &IrExpr) -> bool {
    matches!(
        expr.kind,
        IrExprKind::String(_) | IrExprKind::Int(_) | IrExprKind::Float(_) | IrExprKind::BigInt(_)
    )
}

fn lower_number(v: f64, span: SpanInfo) -> IrExpr {
    // Emit Int(i64) for exact safe integers (excluding -0.0).
    const MAX_SAFE: f64 = 9_007_199_254_740_991.0; // 2^53 - 1
    if v.is_finite()
        && v.fract() == 0.0
        && !(v == 0.0 && v.is_sign_negative())
        && (-MAX_SAFE..=MAX_SAFE).contains(&v)
    {
        IrExpr::new(IrExprKind::Int(v as i64), span)
    } else {
        IrExpr::new(IrExprKind::Float(v), span)
    }
}

fn format_regexp_flags(flags: RegExpFlags) -> String {
    let mut s = String::new();
    if flags.contains(RegExpFlags::D) {
        s.push('d');
    }
    if flags.contains(RegExpFlags::G) {
        s.push('g');
    }
    if flags.contains(RegExpFlags::I) {
        s.push('i');
    }
    if flags.contains(RegExpFlags::M) {
        s.push('m');
    }
    if flags.contains(RegExpFlags::S) {
        s.push('s');
    }
    if flags.contains(RegExpFlags::U) {
        s.push('u');
    }
    if flags.contains(RegExpFlags::V) {
        s.push('v');
    }
    if flags.contains(RegExpFlags::Y) {
        s.push('y');
    }
    s
}

fn is_create_require_call(expr: &Expression<'_>) -> bool {
    let Expression::CallExpression(call) = unwrap_parens(expr) else {
        return false;
    };
    match unwrap_parens(&call.callee) {
        Expression::Identifier(id) => id.name.as_str() == "createRequire",
        Expression::StaticMemberExpression(sm) => sm.property.name.as_str() == "createRequire",
        _ => false,
    }
}

fn unwrap_parens<'a>(mut expr: &'a Expression<'a>) -> &'a Expression<'a> {
    loop {
        match expr {
            Expression::ParenthesizedExpression(p) => expr = &p.expression,
            Expression::TSAsExpression(e) => expr = &e.expression,
            Expression::TSSatisfiesExpression(e) => expr = &e.expression,
            Expression::TSTypeAssertion(e) => expr = &e.expression,
            Expression::TSNonNullExpression(e) => expr = &e.expression,
            Expression::TSInstantiationExpression(e) => expr = &e.expression,
            _ => return expr,
        }
    }
}

/// Build `("default" in mod) ? mod.default : mod` for seamless ESM/CJS/Node/OTP default imports.
fn make_default_interop_expr(mod_expr: IrExpr, span: SpanInfo) -> IrExpr {
    IrExpr::new(
        IrExprKind::Conditional {
            cond: Box::new(IrExpr::new(
                IrExprKind::Binary {
                    op: BinaryOp::In,
                    left: Box::new(IrExpr::new(IrExprKind::String("default".into()), span)),
                    right: Box::new(mod_expr.clone()),
                },
                span,
            )),
            consequent: Box::new(IrExpr::new(
                IrExprKind::Member {
                    object: Box::new(mod_expr.clone()),
                    property: Box::new(IrExpr::new(IrExprKind::String("default".into()), span)),
                },
                span,
            )),
            alternate: Box::new(mod_expr),
        },
        span,
    )
}

fn make_nullish_delete(tmp: LocalId, obj: IrExpr, prop: IrExpr, span: SpanInfo) -> IrExpr {
    let is_nullish = IrExpr::new(
        IrExprKind::Logical {
            op: LogicalOp::Or,
            left: Box::new(IrExpr::new(
                IrExprKind::Binary {
                    op: BinaryOp::StrictEq,
                    left: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                    right: Box::new(IrExpr::new(IrExprKind::Null, span)),
                },
                span,
            )),
            right: Box::new(IrExpr::new(
                IrExprKind::Binary {
                    op: BinaryOp::StrictEq,
                    left: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                    right: Box::new(IrExpr::new(IrExprKind::Undefined, span)),
                },
                span,
            )),
        },
        span,
    );
    IrExpr::new(
        IrExprKind::BlockExpr {
            stmts: vec![IrStmt::new(
                IrStmtKind::VarDecl {
                    local: tmp,
                    init: Some(obj),
                    is_cell: false,
                },
                span,
            )],
            result: Box::new(IrExpr::new(
                IrExprKind::Conditional {
                    cond: Box::new(is_nullish),
                    consequent: Box::new(IrExpr::new(IrExprKind::Bool(true), span)),
                    alternate: Box::new(IrExpr::new(
                        IrExprKind::Delete {
                            object: Box::new(IrExpr::new(IrExprKind::Local(tmp), span)),
                            property: Box::new(prop),
                        },
                        span,
                    )),
                },
                span,
            )),
        },
        span,
    )
}

fn simple_target_export_names(
    target: &SimpleAssignmentTarget<'_>,
    stack: &[FuncBuilder],
) -> Vec<String> {
    if let SimpleAssignmentTarget::AssignmentTargetIdentifier(id) = target {
        find_export_names_for_local(stack, id.name.as_str())
    } else {
        Vec::new()
    }
}

fn map_binary_op(op: BinaryOperator) -> BinaryOp {
    match op {
        BinaryOperator::Equality => BinaryOp::Eq,
        BinaryOperator::Inequality => BinaryOp::Neq,
        BinaryOperator::StrictEquality => BinaryOp::StrictEq,
        BinaryOperator::StrictInequality => BinaryOp::StrictNeq,
        BinaryOperator::LessThan => BinaryOp::Lt,
        BinaryOperator::LessEqualThan => BinaryOp::Lte,
        BinaryOperator::GreaterThan => BinaryOp::Gt,
        BinaryOperator::GreaterEqualThan => BinaryOp::Gte,
        BinaryOperator::ShiftLeft => BinaryOp::Shl,
        BinaryOperator::ShiftRight => BinaryOp::Shr,
        BinaryOperator::ShiftRightZeroFill => BinaryOp::Ushr,
        BinaryOperator::Addition => BinaryOp::Add,
        BinaryOperator::Subtraction => BinaryOp::Sub,
        BinaryOperator::Multiplication => BinaryOp::Mul,
        BinaryOperator::Division => BinaryOp::Div,
        BinaryOperator::Remainder => BinaryOp::Rem,
        BinaryOperator::BitwiseOR => BinaryOp::BitOr,
        BinaryOperator::BitwiseXOR => BinaryOp::BitXor,
        BinaryOperator::BitwiseAnd => BinaryOp::BitAnd,
        BinaryOperator::In => BinaryOp::In,
        BinaryOperator::Instanceof => BinaryOp::Instanceof,
        BinaryOperator::Exponential => BinaryOp::Pow,
    }
}

fn map_logical_op(op: LogicalOperator) -> LogicalOp {
    match op {
        LogicalOperator::And => LogicalOp::And,
        LogicalOperator::Or => LogicalOp::Or,
        LogicalOperator::Coalesce => LogicalOp::NullishCoalesce,
    }
}

fn map_compound_assign_op(op: AssignmentOperator) -> BinaryOp {
    match op {
        AssignmentOperator::Addition => BinaryOp::Add,
        AssignmentOperator::Subtraction => BinaryOp::Sub,
        AssignmentOperator::Multiplication => BinaryOp::Mul,
        AssignmentOperator::Division => BinaryOp::Div,
        AssignmentOperator::Remainder => BinaryOp::Rem,
        AssignmentOperator::ShiftLeft => BinaryOp::Shl,
        AssignmentOperator::ShiftRight => BinaryOp::Shr,
        AssignmentOperator::ShiftRightZeroFill => BinaryOp::Ushr,
        AssignmentOperator::BitwiseOR => BinaryOp::BitOr,
        AssignmentOperator::BitwiseXOR => BinaryOp::BitXor,
        AssignmentOperator::BitwiseAnd => BinaryOp::BitAnd,
        AssignmentOperator::Exponential => BinaryOp::Pow,
        AssignmentOperator::Assign
        | AssignmentOperator::LogicalAnd
        | AssignmentOperator::LogicalOr
        | AssignmentOperator::LogicalNullish => unreachable!(),
    }
}

fn collect_binding_pattern_names(pattern: &BindingPattern<'_>, out: &mut Vec<String>) {
    match pattern {
        BindingPattern::BindingIdentifier(id) => out.push(id.name.to_string()),
        BindingPattern::AssignmentPattern(ap) => collect_binding_pattern_names(&ap.left, out),
        BindingPattern::ObjectPattern(obj) => {
            for prop in &obj.properties {
                collect_binding_pattern_names(&prop.value, out);
            }
            if let Some(rest) = &obj.rest {
                collect_binding_pattern_names(&rest.argument, out);
            }
        }
        BindingPattern::ArrayPattern(arr) => {
            for elem in &arr.elements {
                if let Some(pat) = elem.as_binding_pattern() {
                    collect_binding_pattern_names(pat, out);
                }
            }
            if let Some(rest) = &arr.rest {
                collect_binding_pattern_names(&rest.argument, out);
            }
        }
    }
}

fn collect_hoisted_vars_stmt(stmt: &Statement<'_>, out: &mut Vec<String>) {
    match stmt {
        Statement::VariableDeclaration(vd)
            if vd.kind == VariableDeclarationKind::Var && !vd.declare =>
        {
            for d in &vd.declarations {
                collect_binding_pattern_names(&d.id, out);
            }
        }
        Statement::ExportDeclaration(exp) => {
            if let Declaration::VariableDeclaration(vd) = &exp.declaration
                && vd.kind == VariableDeclarationKind::Var
                && !vd.declare
            {
                for d in &vd.declarations {
                    collect_binding_pattern_names(&d.id, out);
                }
            }
        }
        Statement::BlockStatement(b) => {
            for s in &b.body {
                collect_hoisted_vars_stmt(s, out);
            }
        }
        Statement::IfStatement(i) => {
            collect_hoisted_vars_stmt(&i.consequent, out);
            if let Some(alt) = &i.alternate {
                collect_hoisted_vars_stmt(alt, out);
            }
        }
        Statement::WhileStatement(w) => collect_hoisted_vars_stmt(&w.body, out),
        Statement::DoWhileStatement(dw) => collect_hoisted_vars_stmt(&dw.body, out),
        Statement::ForStatement(f) => {
            if let Some(ForStatementInit::VariableDeclaration(vd)) = &f.init
                && vd.kind == VariableDeclarationKind::Var
            {
                for d in &vd.declarations {
                    collect_binding_pattern_names(&d.id, out);
                }
            }
            collect_hoisted_vars_stmt(&f.body, out);
        }
        Statement::ForInStatement(fi) => {
            if let ForStatementLeft::VariableDeclaration(vd) = &fi.left
                && vd.kind == VariableDeclarationKind::Var
            {
                for d in &vd.declarations {
                    collect_binding_pattern_names(&d.id, out);
                }
            }
            collect_hoisted_vars_stmt(&fi.body, out);
        }
        Statement::ForOfStatement(fo) => {
            if let ForStatementLeft::VariableDeclaration(vd) = &fo.left
                && vd.kind == VariableDeclarationKind::Var
            {
                for d in &vd.declarations {
                    collect_binding_pattern_names(&d.id, out);
                }
            }
            collect_hoisted_vars_stmt(&fo.body, out);
        }
        Statement::SwitchStatement(sw) => {
            for c in &sw.cases {
                for s in &c.consequent {
                    collect_hoisted_vars_stmt(s, out);
                }
            }
        }
        Statement::LabeledStatement(l) => collect_hoisted_vars_stmt(&l.body, out),
        Statement::TryStatement(tr) => {
            for s in &tr.block.body {
                collect_hoisted_vars_stmt(s, out);
            }
            if let Some(h) = &tr.handler {
                for s in &h.body.body {
                    collect_hoisted_vars_stmt(s, out);
                }
            }
            if let Some(fin) = &tr.finalizer {
                for s in &fin.body {
                    collect_hoisted_vars_stmt(s, out);
                }
            }
        }
        Statement::WithStatement(w) => collect_hoisted_vars_stmt(&w.body, out),
        _ => {}
    }
}

/// Insert `inits` immediately after any `SuperCall` inside a derived class constructor,
/// including minified esbuild comma sequences `(super(), this.x = 1)` and `return (super(), this.x = 1)`.
fn inject_after_super_call(stmts: &mut Vec<IrStmt>, inits: &[IrStmt]) -> bool {
    let mut inserted = false;
    let mut i = 0;
    while i < stmts.len() {
        let span = stmts[i].span;
        // Handle `super(), e2, ...` and `return (super(), e2, ...)` by splitting immediately after super()
        let split_seq = match &stmts[i].kind {
            IrStmtKind::Expr(IrExpr {
                kind: IrExprKind::Sequence(list),
                ..
            }) => list
                .iter()
                .position(expr_contains_super_call)
                .map(|pos| (false, pos)),
            IrStmtKind::Return(Some(IrExpr {
                kind: IrExprKind::Sequence(list),
                ..
            })) => list
                .iter()
                .position(expr_contains_super_call)
                .map(|pos| (true, pos)),
            _ => None,
        };
        if let Some((is_return, super_pos)) = split_seq {
            let old = stmts.remove(i);
            let list = match old.kind {
                IrStmtKind::Expr(IrExpr {
                    kind: IrExprKind::Sequence(list),
                    ..
                })
                | IrStmtKind::Return(Some(IrExpr {
                    kind: IrExprKind::Sequence(list),
                    ..
                })) => list,
                _ => unreachable!(),
            };
            let mut replacement: Vec<IrStmt> = Vec::with_capacity(list.len() + inits.len());
            let mut iter = list.into_iter().enumerate().peekable();
            while let Some((idx, expr)) = iter.next() {
                let is_last = iter.peek().is_none();
                if is_return && is_last && idx > super_pos {
                    replacement.push(IrStmt::new(IrStmtKind::Return(Some(expr)), span));
                } else if is_return && is_last && idx == super_pos {
                    // `return (..., super())` -> execute super(), run field inits, then return `this`
                    replacement.push(IrStmt::new(IrStmtKind::Expr(expr), span));
                    replacement.extend(inits.iter().cloned());
                    replacement.push(IrStmt::new(
                        IrStmtKind::Return(Some(IrExpr::new(IrExprKind::This, span))),
                        span,
                    ));
                    continue;
                } else {
                    replacement.push(IrStmt::new(IrStmtKind::Expr(expr), span));
                }
                if idx == super_pos {
                    replacement.extend(inits.iter().cloned());
                }
            }
            let added = replacement.len();
            for (offset, st) in replacement.into_iter().enumerate() {
                stmts.insert(i + offset, st);
            }
            i += added;
            inserted = true;
            continue;
        }

        // Handle `return super(...)` directly
        if let IrStmtKind::Return(Some(e)) = &stmts[i].kind
            && expr_contains_super_call(e)
        {
            let old = stmts.remove(i);
            if let IrStmtKind::Return(Some(super_e)) = old.kind {
                let mut replacement = Vec::with_capacity(inits.len() + 2);
                replacement.push(IrStmt::new(IrStmtKind::Expr(super_e), span));
                replacement.extend(inits.iter().cloned());
                replacement.push(IrStmt::new(
                    IrStmtKind::Return(Some(IrExpr::new(IrExprKind::This, span))),
                    span,
                ));
                let added = replacement.len();
                for (offset, st) in replacement.into_iter().enumerate() {
                    stmts.insert(i + offset, st);
                }
                i += added;
                inserted = true;
                continue;
            }
        }

        let is_super = match &stmts[i].kind {
            IrStmtKind::Expr(e) => expr_contains_super_call(e),
            IrStmtKind::VarDecl { init: Some(e), .. } => expr_contains_super_call(e),
            _ => false,
        };
        if is_super {
            for (offset, init) in inits.iter().enumerate() {
                stmts.insert(i + 1 + offset, init.clone());
            }
            i += 1 + inits.len();
            inserted = true;
            continue;
        }
        match &mut stmts[i].kind {
            IrStmtKind::Block(inner) => {
                if inject_after_super_call(inner, inits) {
                    inserted = true;
                }
            }
            IrStmtKind::If {
                then_branch,
                else_branch,
                ..
            } => {
                if inject_after_super_call(then_branch, inits) {
                    inserted = true;
                }
                if inject_after_super_call(else_branch, inits) {
                    inserted = true;
                }
            }
            IrStmtKind::Try { body, catch, .. } => {
                if inject_after_super_call(body, inits) {
                    inserted = true;
                }
                if let Some(c) = catch
                    && inject_after_super_call(&mut c.body, inits)
                {
                    inserted = true;
                }
            }
            _ => {}
        }
        i += 1;
    }
    inserted
}

fn expr_contains_super_call(expr: &IrExpr) -> bool {
    match &expr.kind {
        IrExprKind::SuperCall { .. } => true,
        IrExprKind::Sequence(list) => list.iter().any(expr_contains_super_call),
        IrExprKind::Assign { value, .. } => expr_contains_super_call(value),
        IrExprKind::BlockExpr { stmts, result } => {
            expr_contains_super_call(result)
                || stmts.iter().any(|s| match &s.kind {
                    IrStmtKind::Expr(e) => expr_contains_super_call(e),
                    _ => false,
                })
        }
        _ => false,
    }
}

enum ExportFnKind {
    None,
    Named,
    Default,
}

/// Returns `true` iff `stmt` contains any `IdentifierReference` matching `names` or `"eval"`,
/// or any `WithStatement` (exhaustively walking all nested expressions, blocks, and functions).
fn ast_stmt_mentions_any_ident<'a>(stmt: &Statement<'a>, names: &HashSet<&str>) -> bool {
    use oxc_ast_visit::Visit;
    struct Finder<'b> {
        names: &'b HashSet<&'b str>,
        found: bool,
    }
    impl<'a, 'b> Visit<'a> for Finder<'b> {
        fn visit_identifier_reference(&mut self, ident: &oxc_ast::ast::IdentifierReference<'a>) {
            if self.found {
                return;
            }
            let s = ident.name.as_str();
            if s == "eval" || self.names.contains(s) {
                self.found = true;
            }
        }
        fn visit_with_statement(&mut self, _stmt: &oxc_ast::ast::WithStatement<'a>) {
            self.found = true;
        }
    }
    let mut finder = Finder {
        names,
        found: false,
    };
    finder.visit_statement(stmt);
    finder.found
}

fn ir_stmts_mention_local(stmts: &[IrStmt], lid: LocalId) -> bool {
    stmts.iter().any(|s| ir_stmt_mentions_local(s, lid))
}

fn ir_stmt_mentions_local(stmt: &IrStmt, lid: LocalId) -> bool {
    match &stmt.kind {
        IrStmtKind::Empty
        | IrStmtKind::Debugger
        | IrStmtKind::Break(_)
        | IrStmtKind::Continue(_)
        | IrStmtKind::ExportAll { .. } => false,
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportNamed { value: e, .. }
        | IrStmtKind::ExportDefault { value: e } => ir_expr_mentions_local(e, lid),
        IrStmtKind::Return(opt) => opt.as_ref().is_some_and(|e| ir_expr_mentions_local(e, lid)),
        IrStmtKind::VarDecl { local, init, .. } => {
            *local == lid || init.as_ref().is_some_and(|e| ir_expr_mentions_local(e, lid))
        }
        IrStmtKind::Block(s) => ir_stmts_mention_local(s, lid),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            ir_expr_mentions_local(cond, lid)
                || ir_stmts_mention_local(then_branch, lid)
                || ir_stmts_mention_local(else_branch, lid)
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { body, cond, .. } => {
            ir_expr_mentions_local(cond, lid) || ir_stmts_mention_local(body, lid)
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            ir_stmts_mention_local(init, lid)
                || cond.as_ref().is_some_and(|e| ir_expr_mentions_local(e, lid))
                || update.as_ref().is_some_and(|e| ir_expr_mentions_local(e, lid))
                || ir_stmts_mention_local(body, lid)
        }
        IrStmtKind::ForIn {
            target,
            object,
            body,
            ..
        } => {
            ir_target_mentions_local(target, lid)
                || ir_expr_mentions_local(object, lid)
                || ir_stmts_mention_local(body, lid)
        }
        IrStmtKind::ForOf {
            target,
            iterable,
            body,
            ..
        } => {
            ir_target_mentions_local(target, lid)
                || ir_expr_mentions_local(iterable, lid)
                || ir_stmts_mention_local(body, lid)
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            ir_expr_mentions_local(discriminant, lid)
                || cases.iter().any(|c| {
                    c.test.as_ref().is_some_and(|t| ir_expr_mentions_local(t, lid))
                        || ir_stmts_mention_local(&c.consequent, lid)
                })
        }
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            ir_stmts_mention_local(body, lid)
                || catch.as_ref().is_some_and(|c| {
                    c.binding == Some(lid) || ir_stmts_mention_local(&c.body, lid)
                })
                || finally.as_ref().is_some_and(|f| ir_stmts_mention_local(f, lid))
        }
        IrStmtKind::Labeled { body, .. } => ir_stmt_mentions_local(body, lid),
    }
}

fn ir_target_mentions_local(target: &IrAssignTarget, lid: LocalId) -> bool {
    match target {
        IrAssignTarget::Local(l) | IrAssignTarget::CellLocal(l) => *l == lid,
        IrAssignTarget::Member { object, property } => {
            ir_expr_mentions_local(object, lid) || ir_expr_mentions_local(property, lid)
        }
        IrAssignTarget::PrivateMember { object, .. } => ir_expr_mentions_local(object, lid),
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => ir_expr_mentions_local(super_class, lid) || ir_expr_mentions_local(property, lid),
        _ => false,
    }
}

fn ir_expr_mentions_local(expr: &IrExpr, lid: LocalId) -> bool {
    match &expr.kind {
        IrExprKind::Local(l) | IrExprKind::CellLocal(l) => *l == lid,
        IrExprKind::MakeClosure { captures, .. } => captures
            .iter()
            .any(|c| matches!(c, sunbeam_ir::CaptureSource::ParentLocal(l) if *l == lid)),
        IrExprKind::Class {
            super_class,
            ctor_captures,
            members,
            static_init_captures,
            ..
        } => {
            ctor_captures
                .iter()
                .any(|c| matches!(c, sunbeam_ir::CaptureSource::ParentLocal(l) if *l == lid))
                || static_init_captures
                    .iter()
                    .any(|c| matches!(c, sunbeam_ir::CaptureSource::ParentLocal(l) if *l == lid))
                || super_class
                    .as_deref()
                    .is_some_and(|sc| ir_expr_mentions_local(sc, lid))
                || members.iter().any(|m| {
                    ir_expr_mentions_local(&m.key, lid) || ir_expr_mentions_local(&m.func, lid)
                })
        }
        IrExprKind::Array(elems) => elems.iter().any(|el| match el {
            IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => ir_expr_mentions_local(e, lid),
            IrArrayElem::Hole => false,
        }),
        IrExprKind::Object(props) => props.iter().any(|p| match p {
            IrObjProp::KeyValue { key, value } => {
                ir_expr_mentions_local(key, lid) || ir_expr_mentions_local(value, lid)
            }
            IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                ir_expr_mentions_local(key, lid) || ir_expr_mentions_local(func, lid)
            }
            IrObjProp::Spread(e) => ir_expr_mentions_local(e, lid),
        }),
        IrExprKind::TemplateLiteral { exprs, .. } => {
            exprs.iter().any(|e| ir_expr_mentions_local(e, lid))
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            ir_expr_mentions_local(tag, lid)
                || this_expr
                    .as_deref()
                    .is_some_and(|t| ir_expr_mentions_local(t, lid))
                || exprs.iter().any(|e| ir_expr_mentions_local(e, lid))
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => {
            ir_expr_mentions_local(object, lid) || ir_expr_mentions_local(property, lid)
        }
        IrExprKind::PrivateMember { object, .. } => ir_expr_mentions_local(object, lid),
        IrExprKind::InitPrivate { object, value, .. } => {
            ir_expr_mentions_local(object, lid) || ir_expr_mentions_local(value, lid)
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => ir_expr_mentions_local(super_class, lid) || ir_expr_mentions_local(property, lid),
        IrExprKind::SuperCall { super_class, args } => {
            ir_expr_mentions_local(super_class, lid)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    ir_expr_mentions_local(e, lid)
                })
        }
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => {
            ir_expr_mentions_local(super_class, lid)
                || ir_expr_mentions_local(property, lid)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    ir_expr_mentions_local(e, lid)
                })
        }
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            ir_expr_mentions_local(callee, lid)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    ir_expr_mentions_local(e, lid)
                })
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            ir_expr_mentions_local(object, lid)
                || ir_expr_mentions_local(property, lid)
                || args.iter().any(|a| {
                    let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                    ir_expr_mentions_local(e, lid)
                })
        }
        IrExprKind::OptionalChain { base, chain } => {
            ir_expr_mentions_local(base, lid)
                || chain.iter().any(|step| match step {
                    IrOptionalOp::Member { property, .. } => ir_expr_mentions_local(property, lid),
                    IrOptionalOp::Call { args, .. } => args.iter().any(|a| {
                        let (IrCallArg::Expr(e) | IrCallArg::Spread(e)) = a;
                        ir_expr_mentions_local(e, lid)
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
        } => ir_expr_mentions_local(operand, lid),
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            ir_expr_mentions_local(left, lid) || ir_expr_mentions_local(right, lid)
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            ir_expr_mentions_local(cond, lid)
                || ir_expr_mentions_local(consequent, lid)
                || ir_expr_mentions_local(alternate, lid)
        }
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            ir_target_mentions_local(target, lid) || ir_expr_mentions_local(value, lid)
        }
        IrExprKind::Update { target, .. } => ir_target_mentions_local(target, lid),
        IrExprKind::Sequence(exprs) => exprs.iter().any(|e| ir_expr_mentions_local(e, lid)),
        IrExprKind::Yield { value, .. } => value
            .as_deref()
            .is_some_and(|e| ir_expr_mentions_local(e, lid)),
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => {
            ir_expr_mentions_local(source, lid)
                || excluded_keys.iter().any(|k| ir_expr_mentions_local(k, lid))
        }
        IrExprKind::BlockExpr { stmts, result } => {
            ir_stmts_mention_local(stmts, lid) || ir_expr_mentions_local(result, lid)
        }
        _ => false,
    }
}
