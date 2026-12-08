//! TypeScript/JavaScript frontend using OXC, lowering projects into `tsbeam-ir`.

pub mod lower;
pub mod parser;
pub mod resolver;
pub mod scope;
pub mod tsconfig;

#[cfg(test)]
mod tests;

use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};

use oxc_allocator::Allocator;
use oxc_ast::ast::{Program, Statement};
use thiserror::Error;
use tsbeam_ir::{
    ErlExternFile, FuncId, FunctionKind, ImportSource, IrExpr, IrExprKind, IrFunction, IrModule,
    IrObjProp, IrProject, IrStmt, IrStmtKind, ModuleFormat, SpanInfo, module_atom_name,
    validate_module,
};

pub use lower::{LoweredModule, ModuleLowerer};
pub use parser::{LineIndex, build_transform_options, parse_and_transform, source_type_for_path};
pub use resolver::{
    ModuleResolver, NODE_BUILTINS, ResolvedImport, extract_erl_module_name, is_node_builtin,
    normalize_node_specifier,
};
pub use tsconfig::{PackageJson, TsCompilerOptions, TsConfig, strip_jsonc};

/// Errors produced by `tsbeam-frontend`.
#[derive(Debug, Error)]
pub enum FrontendError {
    #[error("I/O error reading {path}: {source}")]
    Io {
        path: String,
        #[source]
        source: std::io::Error,
    },
    #[error("tsconfig error: {0}")]
    TsConfig(String),
    #[error("failed to resolve '{specifier}' from '{from}': {reason}")]
    Resolve {
        specifier: String,
        from: String,
        reason: String,
    },
    #[error("parse error:\n{0}")]
    Parse(String),
    #[error("transform error:\n{0}")]
    Transform(String),
    #[error("lowering error: {0}")]
    Lower(String),
    #[error("IR validation error in {module}: {source}")]
    IrValidation {
        module: String,
        #[source]
        source: tsbeam_ir::IrValidationError,
    },
}

/// Configuration options for frontend compilation.
#[derive(Debug, Clone, Default)]
pub struct FrontendOptions {
    /// Explicit project root directory (defaults to tsconfig/package.json dir or entry parent).
    pub project_root: Option<PathBuf>,
    /// Explicit `tsconfig.json` path (auto-discovered upward from entry if `None`).
    pub tsconfig_path: Option<PathBuf>,
    /// Explicit in-memory `TsConfig` override (takes precedence over disk discovery).
    pub tsconfig: Option<TsConfig>,
}

/// Compile a TypeScript/JavaScript project starting from `entry`, recursively resolving
/// and lowering the entire transitive module graph (including circular imports and `.erl` externs).
pub fn compile_project(
    entry: &Path,
    options: &FrontendOptions,
) -> Result<IrProject, FrontendError> {
    let canonical_entry = std::fs::canonicalize(entry).map_err(|source| FrontendError::Io {
        path: entry.display().to_string(),
        source,
    })?;

    let tsconfig = load_effective_tsconfig(&canonical_entry, options)?;
    let project_root = determine_project_root(&canonical_entry, options, tsconfig.as_ref());
    let resolver = ModuleResolver::new(project_root, tsconfig.clone());

    let (entry_atom, _) = resolver.module_identity(&canonical_entry);

    let mut queue = VecDeque::new();
    let mut visited = HashSet::new();
    queue.push_back(canonical_entry.clone());
    visited.insert(canonical_entry);

    let mut modules = Vec::new();
    let mut erl_externs = Vec::new();
    let mut seen_externs = HashSet::new();

    while let Some(file_path) = queue.pop_front() {
        let lowered = compile_single_file_internal(&file_path, &resolver, tsconfig.as_ref())?;

        for dep in lowered.dependencies {
            let dep_canon = std::fs::canonicalize(&dep).unwrap_or(dep);
            if visited.insert(dep_canon.clone()) {
                queue.push_back(dep_canon);
            }
        }

        for imp in &lowered.ir.imports {
            if let ImportSource::ErlExtern {
                module_atom,
                source_path: Some(src),
            } = &imp.source
                && seen_externs.insert((module_atom.clone(), src.clone()))
            {
                erl_externs.push(ErlExternFile {
                    module_atom: module_atom.clone(),
                    source_path: src.clone(),
                });
            }
        }

        modules.push(lowered.ir);
    }

    Ok(IrProject {
        entry_module: entry_atom,
        modules,
        erl_externs,
    })
}

/// Compile a single file on disk into an `IrModule`.
pub fn compile_file(
    path: &Path,
    project_root: &Path,
    options: &FrontendOptions,
) -> Result<IrModule, FrontendError> {
    let canonical = std::fs::canonicalize(path).map_err(|source| FrontendError::Io {
        path: path.display().to_string(),
        source,
    })?;
    let tsconfig = load_effective_tsconfig(&canonical, options)?;
    let resolver = ModuleResolver::new(project_root.to_path_buf(), tsconfig.clone());
    let lowered = compile_single_file_internal(&canonical, &resolver, tsconfig.as_ref())?;
    Ok(lowered.ir)
}

/// Compile an in-memory TypeScript/JavaScript source snippet into an `IrModule`.
///
/// Useful for unit tests and single-file evaluation.
pub fn compile_source(source: &str, filename: &str) -> Result<IrModule, FrontendError> {
    compile_source_with_options(source, filename, &FrontendOptions::default())
}

/// Compile an in-memory source snippet with custom `FrontendOptions`.
pub fn compile_source_with_options(
    source: &str,
    filename: &str,
    options: &FrontendOptions,
) -> Result<IrModule, FrontendError> {
    let path = PathBuf::from(filename);
    let project_root = options
        .project_root
        .clone()
        .unwrap_or_else(|| PathBuf::from("."));
    let tsconfig = options.tsconfig.clone();
    let resolver = ModuleResolver::new(project_root, tsconfig.clone());
    let atom = module_atom_name(filename);

    if filename.ends_with(".json") {
        return lower_json_module(source, filename, &atom);
    }

    let allocator = Allocator::default();
    let (program, line_index) = parse_and_transform(&allocator, source, &path, tsconfig.as_ref())?;
    let format = detect_module_format(&path, &program);
    let is_strict = format == ModuleFormat::Esm || tsconfig_is_strict(tsconfig.as_ref());

    let lowerer = ModuleLowerer::new(
        &path,
        filename.to_string(),
        atom,
        format,
        is_strict,
        &line_index,
        &resolver,
    );
    let lowered = lowerer.lower_program(&program)?;
    validate_module(&lowered.ir).map_err(|e| FrontendError::IrValidation {
        module: lowered.ir.source_path.clone(),
        source: e,
    })?;
    Ok(lowered.ir)
}

fn compile_single_file_internal(
    file_path: &Path,
    resolver: &ModuleResolver,
    tsconfig: Option<&TsConfig>,
) -> Result<LoweredModule, FrontendError> {
    let source = std::fs::read_to_string(file_path).map_err(|source| FrontendError::Io {
        path: file_path.display().to_string(),
        source,
    })?;
    let (module_atom, rel_path) = resolver.module_identity(file_path);

    // Handle JSON imports (`import pkg from "./package.json"`).
    if file_path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("json"))
    {
        let ir = lower_json_module(&source, &rel_path, &module_atom)?;
        return Ok(LoweredModule {
            ir,
            dependencies: Vec::new(),
        });
    }

    let allocator = Allocator::default();
    let (program, line_index) = parse_and_transform(&allocator, &source, file_path, tsconfig)?;
    let format = detect_module_format(file_path, &program);
    let is_strict = format == ModuleFormat::Esm || tsconfig_is_strict(tsconfig);

    let lowerer = ModuleLowerer::new(
        file_path,
        rel_path,
        module_atom,
        format,
        is_strict,
        &line_index,
        resolver,
    );
    let lowered = lowerer.lower_program(&program)?;
    validate_module(&lowered.ir).map_err(|e| FrontendError::IrValidation {
        module: lowered.ir.source_path.clone(),
        source: e,
    })?;
    Ok(lowered)
}

fn load_effective_tsconfig(
    entry: &Path,
    options: &FrontendOptions,
) -> Result<Option<TsConfig>, FrontendError> {
    if let Some(cfg) = &options.tsconfig {
        return Ok(Some(cfg.clone()));
    }
    if let Some(cfg_path) = &options.tsconfig_path {
        return Ok(Some(TsConfig::load(cfg_path)?));
    }
    if let Some(discovered) = TsConfig::discover(entry) {
        return Ok(Some(TsConfig::load(&discovered)?));
    }
    Ok(None)
}

fn determine_project_root(
    entry: &Path,
    options: &FrontendOptions,
    tsconfig: Option<&TsConfig>,
) -> PathBuf {
    if let Some(root) = &options.project_root {
        return root.clone();
    }
    if let Some(cfg) = tsconfig {
        return cfg.config_dir.clone();
    }
    if let Some((pkg_path, _)) = PackageJson::find_nearest(entry)
        && let Some(parent) = pkg_path.parent()
    {
        return parent.to_path_buf();
    }
    entry
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn tsconfig_is_strict(tsconfig: Option<&TsConfig>) -> bool {
    tsconfig
        .and_then(|c| c.compiler_options.strict)
        .unwrap_or(false)
}

fn detect_module_format(path: &Path, program: &Program<'_>) -> ModuleFormat {
    match path.extension().and_then(|e| e.to_str()) {
        Some("mjs" | "mts") => return ModuleFormat::Esm,
        Some("cjs" | "cts") => return ModuleFormat::Cjs,
        _ => {}
    }

    let has_esm_syntax = program.body.iter().any(|stmt| {
        matches!(
            stmt,
            Statement::ImportDeclaration(_)
                | Statement::ExportDeclaration(_)
                | Statement::ExportNamedDeclaration(_)
                | Statement::ExportFromDeclaration(_)
                | Statement::ExportDefaultDeclaration(_)
                | Statement::ExportAllDeclaration(_)
        )
    });
    if has_esm_syntax {
        return ModuleFormat::Esm;
    }

    if let Some((_, pkg)) = PackageJson::find_nearest(path) {
        if pkg.is_esm() {
            return ModuleFormat::Esm;
        }
        if pkg.package_type.as_deref() == Some("commonjs") {
            return ModuleFormat::Cjs;
        }
    }

    // Default `.ts`/`.tsx` without CJS markers to ESM, `.js`/`.jsx` to CJS.
    match path.extension().and_then(|e| e.to_str()) {
        Some("ts" | "tsx") => ModuleFormat::Esm,
        _ => ModuleFormat::Cjs,
    }
}

/// Lower a `.json` file into a valid `IrModule` exporting its parsed JSON value as default
/// (and as `module.exports` for CJS `require("./data.json")`).
fn lower_json_module(
    source: &str,
    rel_path: &str,
    module_atom: &str,
) -> Result<IrModule, FrontendError> {
    let val: serde_json::Value = serde_json::from_str(source)
        .map_err(|e| FrontendError::Parse(format!("{rel_path}: invalid JSON: {e}")))?;
    let span = SpanInfo::new(1, 1);
    let ir_val = json_to_ir_expr(&val, span);
    let body = vec![IrStmt::new(
        IrStmtKind::Expr(IrExpr::new(
            IrExprKind::Assign {
                target: tsbeam_ir::IrAssignTarget::Member {
                    object: Box::new(IrExpr::new(IrExprKind::ModuleObject, span)),
                    property: Box::new(IrExpr::new(IrExprKind::String("exports".into()), span)),
                },
                value: Box::new(ir_val),
            },
            span,
        )),
        span,
    )];
    let init_fn = IrFunction {
        id: FuncId(0),
        beam_name: "__fn_0_init".into(),
        js_name: String::new(),
        arity: 0,
        kind: FunctionKind::ModuleInit,
        is_strict: true,
        params: Vec::new(),
        locals: Vec::new(),
        captures: Vec::new(),
        uses_arguments: false,
        uses_this: false,
        body,
        span,
    };
    let ir = IrModule {
        module_atom: module_atom.to_string(),
        source_path: rel_path.to_string(),
        format: ModuleFormat::Cjs,
        is_strict: true,
        imports: Vec::new(),
        init_fn: FuncId(0),
        functions: vec![init_fn],
    };
    validate_module(&ir).map_err(|e| FrontendError::IrValidation {
        module: ir.source_path.clone(),
        source: e,
    })?;
    Ok(ir)
}

fn json_to_ir_expr(val: &serde_json::Value, span: SpanInfo) -> IrExpr {
    match val {
        serde_json::Value::Null => IrExpr::new(IrExprKind::Null, span),
        serde_json::Value::Bool(b) => IrExpr::new(IrExprKind::Bool(*b), span),
        serde_json::Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                IrExpr::new(IrExprKind::Int(i), span)
            } else {
                IrExpr::new(IrExprKind::Float(n.as_f64().unwrap_or(0.0)), span)
            }
        }
        serde_json::Value::String(s) => IrExpr::new(IrExprKind::String(s.clone()), span),
        serde_json::Value::Array(arr) => IrExpr::new(
            IrExprKind::Array(
                arr.iter()
                    .map(|v| tsbeam_ir::IrArrayElem::Expr(json_to_ir_expr(v, span)))
                    .collect(),
            ),
            span,
        ),
        serde_json::Value::Object(map) => IrExpr::new(
            IrExprKind::Object(
                map.iter()
                    .map(|(k, v)| IrObjProp::KeyValue {
                        key: IrExpr::new(IrExprKind::String(k.clone()), span),
                        value: json_to_ir_expr(v, span),
                    })
                    .collect(),
            ),
            span,
        ),
    }
}
