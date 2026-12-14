//! Code generator lowering `sunbeam-ir` modules into genuine Erlang/OTP 29 `.beam` bytecode.
//!
//! Translates every `sunbeam_ir::IrModule` directly into a `sunbeam_beam::BeamModuleBuilder`
//! conforming to `docs/ABI.md`:
//! - Required module exports: `'__sunbeam_init'/0`, `'__sunbeam_exports'/0`, `'__sunbeam_main'/0`,
//!   plus auto-synthesized `module_info/0,1`.
//! - Uniform 3-arity JS function ABI: `'__fn_<id>'(This, ArgsList, EnvTuple) -> JsVal`.
//! - Closures via native BEAM `make_fun3` wrapped with `sunbeam_rt:make_fn/4`.
//! - Exceptions via native BEAM `try` / `try_end` / `try_case` / `build_stacktrace`.
//! - Full stack-frame allocation (`allocate`, `init_yregs`, `deallocate`) verified by OTP 29 `beam_validator`.

mod direct;
mod expr;
mod func;
mod stmt;
mod y_spill;

#[cfg(test)]
mod tests;

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use thiserror::Error;
use sunbeam_beam::{BeamError, BeamModuleBuilder, EtfTerm, FuncDecl, Operand, Reg};
use sunbeam_ir::{
    FuncId, ImportSource, IrModule, IrProject, IrValidationError, ModuleFormat, validate_module,
};

use crate::direct::analyze_module_direct_calls;
use crate::func::compile_ir_function;

/// Errors produced during IR -> BEAM code generation.
#[derive(Debug, Error)]
pub enum CodegenError {
    #[error("IR validation failed: {0}")]
    Validation(#[from] IrValidationError),
    #[error("BEAM assembly failed: {0}")]
    Beam(#[from] BeamError),
    #[error("invalid function reference {0:?}")]
    InvalidFuncId(FuncId),
    #[error("invalid local reference {0} in function '{1}'")]
    InvalidLocal(u32, String),
    #[error("invalid capture reference {0} in function '{1}'")]
    InvalidCapture(u32, String),
    #[error("unmatched break target: {0:?}")]
    InvalidBreak(Option<String>),
    #[error("unmatched continue target: {0:?}")]
    InvalidContinue(Option<String>),
    #[error("I/O error writing .beam file: {0}")]
    Io(#[from] std::io::Error),
}

/// Metadata for a compiled `.beam` module emitted in memory.
#[derive(Debug, Clone)]
pub struct CompiledModule {
    pub module_atom: String,
    pub source_path: String,
    pub beam_bytes: Vec<u8>,
}

/// Compile a single `IrModule` into genuine OTP 29 `.beam` bytecode bytes.
pub fn compile_module(module: &IrModule) -> Result<Vec<u8>, CodegenError> {
    validate_module(module)?;

    let mut mb = BeamModuleBuilder::new(&module.module_atom);
    if !module.source_path.is_empty() {
        mb = mb.with_source_file(&module.source_path);
    }

    // 1. Analyze qualifying direct-entry functions (`direct0..3` / `direct_this0..3`) and
    //    pre-declare BEAM functions (direct functions compile directly to `$direct` without a
    //    redundant 3-arity wrapper since `make_fn_direct/5` wraps the `$direct` fun directly).
    let direct_analysis = analyze_module_direct_calls(module, &mut |name, arity| {
        mb.declare_function(name, arity, false)
    });

    let mut func_decls: HashMap<FuncId, FuncDecl> = HashMap::with_capacity(module.functions.len());
    for ir_fn in &module.functions {
        if !direct_analysis.direct_funcs.contains_key(&ir_fn.id) {
            let decl = mb.declare_function(&ir_fn.beam_name, 3, false);
            func_decls.insert(ir_fn.id, decl);
        }
    }

    let init_decl = func_decls
        .get(&module.init_fn)
        .ok_or(CodegenError::InvalidFuncId(module.init_fn))?
        .clone();

    // 2. Emit required module entrypoints (`docs/ABI.md` §1.2):
    //    - '__sunbeam_init'/0
    //    - '__sunbeam_exports'/0
    //    - '__sunbeam_main'/0
    emit_module_entrypoints(&mut mb, module, &init_decl);

    // 3. Compile every IR function body.
    for ir_fn in &module.functions {
        if let Some(direct_info) = direct_analysis.direct_funcs.get(&ir_fn.id) {
            compile_ir_function(
                &mut mb,
                module,
                ir_fn,
                &direct_info.decl,
                &func_decls,
                &direct_analysis,
                Some(direct_info),
            )?;
        } else {
            let decl = func_decls[&ir_fn.id].clone();
            compile_ir_function(
                &mut mb,
                module,
                ir_fn,
                &decl,
                &func_decls,
                &direct_analysis,
                None,
            )?;
        }
    }

    // 4. Assemble into OTP 29 `.beam` binary bytes.
    Ok(mb.build()?)
}

/// Compile an `IrModule` and write `<out_dir>/<module_atom>.beam` to disk.
pub fn compile_module_to_file(module: &IrModule, out_dir: &Path) -> Result<PathBuf, CodegenError> {
    std::fs::create_dir_all(out_dir)?;
    let bytes = compile_module(module)?;
    let beam_path = out_dir.join(format!("{}.beam", module.module_atom));
    std::fs::write(&beam_path, bytes)?;
    Ok(beam_path)
}

/// Compile every TS/JS module in an `IrProject` to `.beam` files inside `out_dir`.
pub fn compile_project(project: &IrProject, out_dir: &Path) -> Result<Vec<PathBuf>, CodegenError> {
    std::fs::create_dir_all(out_dir)?;
    let mut paths = Vec::with_capacity(project.modules.len());
    for module in &project.modules {
        paths.push(compile_module_to_file(module, out_dir)?);
    }
    Ok(paths)
}

/// Encode `IrModule::require_map` into the constant ETF list expected by `sunbeam_rt:cjs_init/3`.
fn encode_require_map_etf(require_map: &[(String, ImportSource)]) -> EtfTerm {
    let entries = require_map
        .iter()
        .map(|(spec, target)| {
            let target_term = match target {
                ImportSource::Relative {
                    module_atom,
                    resolved_path,
                } => EtfTerm::Tuple(vec![
                    EtfTerm::Atom("mod".into()),
                    EtfTerm::Atom(module_atom.clone()),
                    EtfTerm::utf8_binary(resolved_path),
                ]),
                ImportSource::NodeBuiltin { specifier } => EtfTerm::Tuple(vec![
                    EtfTerm::Atom("node".into()),
                    EtfTerm::utf8_binary(specifier),
                ]),
                ImportSource::SunbeamBuiltin(specifier) => EtfTerm::Tuple(vec![
                    EtfTerm::Atom("sunbeam".into()),
                    EtfTerm::utf8_binary(specifier),
                ]),
                ImportSource::OtpModule { module_atom } => EtfTerm::Tuple(vec![
                    EtfTerm::Atom("otp".into()),
                    EtfTerm::Atom(module_atom.clone()),
                ]),
                ImportSource::ErlExtern {
                    module_atom,
                    source_path,
                } => EtfTerm::Tuple(vec![
                    EtfTerm::Atom("extern".into()),
                    EtfTerm::Atom(module_atom.clone()),
                    EtfTerm::utf8_binary(source_path.as_deref().unwrap_or("")),
                ]),
            };
            EtfTerm::Tuple(vec![EtfTerm::utf8_binary(spec), target_term])
        })
        .collect();
    EtfTerm::List(entries)
}

/// Emit `'__sunbeam_init'/0`, `'__sunbeam_exports'/0`, and `'__sunbeam_main'/0`.
fn emit_module_entrypoints(
    mb: &mut BeamModuleBuilder,
    module: &IrModule,
    init_decl: &FuncDecl,
) {
    let mod_atom = module.module_atom.clone();
    let req_map_etf = encode_require_map_etf(&module.require_map);

    // '__sunbeam_init'/0:
    //   1. Register module path & CJS require map via `sunbeam_rt:cjs_init(?MODULE, SourcePath, ReqMap)`.
    //   2. Determine top-level `this` (CJS -> exports, Script -> globalThis, ESM -> undefined).
    //   3. Call `init_fn(This, [], {})`.
    //   4. Tail-call `sunbeam_rt:cjs_finish(?MODULE)`.
    {
        let mut f = mb.begin_function("__sunbeam_init", 0, true);
        f.allocate(0, 0);
        f.move_op(Operand::atom(mod_atom.clone()), Reg::X(0));
        f.move_op(Operand::string(&module.source_path), Reg::X(1));
        f.move_op(Operand::Literal(req_map_etf), Reg::X(2));
        f.call_ext("sunbeam_rt", "cjs_init", 3);

        match module.format {
            ModuleFormat::Cjs => {
                f.move_op(Operand::atom(mod_atom.clone()), Reg::X(0));
                f.call_ext("sunbeam_rt", "module_exports", 1);
            }
            ModuleFormat::Script => {
                f.call_ext("sunbeam_rt", "global_this", 0);
            }
            ModuleFormat::Esm => {
                f.move_op(Operand::atom("undefined"), Reg::X(0));
            }
        }
        f.move_op(Operand::Nil, Reg::X(1));
        f.move_op(Operand::Literal(EtfTerm::Tuple(Vec::new())), Reg::X(2));
        f.call(3, init_decl.entry_label);
        f.move_op(Operand::atom(mod_atom.clone()), Reg::X(0));
        f.call_ext_last("sunbeam_rt", "cjs_finish", 1, 0);
        f.finish();
    }

    // '__sunbeam_exports'/0 -> sunbeam_rt:import_mod(?MODULE)
    {
        let mut f = mb.begin_function("__sunbeam_exports", 0, true);
        f.move_op(Operand::atom(mod_atom.clone()), Reg::X(0));
        f.call_ext_only("sunbeam_rt", "import_mod", 1);
        f.finish();
    }

    // '__sunbeam_main'/0 -> sunbeam_rt:run_entry(?MODULE)
    {
        let mut f = mb.begin_function("__sunbeam_main", 0, true);
        f.move_op(Operand::atom(mod_atom), Reg::X(0));
        f.call_ext_only("sunbeam_rt", "run_entry", 1);
        f.finish();
    }
}
