//! Module and project graph IR definitions for `tsbeam-ir`.

use serde::{Deserialize, Serialize};

use crate::func::IrFunction;
use crate::types::{ErlExternFile, FuncId, ImportSource, ModuleFormat};

/// Static import metadata recorded on an `IrModule` for dependency traversal.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IrImport {
    pub source: ImportSource,
    pub is_side_effect_only: bool,
}

/// A single compiled TypeScript/JavaScript module ready for BEAM codegen.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrModule {
    /// Deterministic Erlang module atom name (`tsbeam$mod$<sanitized>_<hash8>`).
    pub module_atom: String,
    /// Source file path (for BEAM `Line` chunk & `import.meta.url`).
    pub source_path: String,
    pub format: ModuleFormat,
    pub is_strict: bool,
    /// Static imports discovered in this module.
    pub imports: Vec<IrImport>,
    /// Function ID of the top-level module initializer (`__tsbeam_init` body).
    pub init_fn: FuncId,
    /// All compiled functions in this module (including `init_fn`).
    pub functions: Vec<IrFunction>,
}

/// Complete lowered TypeScript/JavaScript project graph.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrProject {
    /// Erlang module atom name of the project entrypoint.
    pub entry_module: String,
    /// All lowered TS/JS modules in the project graph.
    pub modules: Vec<IrModule>,
    /// All `.erl` extern source files referenced by the project (to compile via `erlc`).
    pub erl_externs: Vec<ErlExternFile>,
}
