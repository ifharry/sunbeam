//! Core primitive IDs, spans, and module/import descriptors for `tsbeam-ir`.

use serde::{Deserialize, Serialize};

/// 1-based source location used for BEAM `Line` debug info and diagnostics.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash, Serialize, Deserialize)]
pub struct SpanInfo {
    pub line: u32,
    pub col: u32,
}

impl SpanInfo {
    pub const fn new(line: u32, col: u32) -> Self {
        Self { line, col }
    }
}

/// Index of a function inside an `IrModule::functions` table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct FuncId(pub u32);

/// Index of a local variable slot inside an `IrFunction::locals` table.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct LocalId(pub u32);

/// Index of a captured variable inside an `IrFunction::captures` table (`EnvTuple` 0-based index).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct CaptureId(pub u32);

/// Module format detected by the frontend.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ModuleFormat {
    Esm,
    Cjs,
    Script,
}

/// Resolved target of an `import` / `export ... from` / `require` specifier.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ImportSource {
    /// Another TypeScript/JavaScript module compiled into the project.
    Relative {
        /// Deterministic Erlang module atom (from `module_atom_name`).
        module_atom: String,
        /// Canonical/relative path of the resolved source file.
        resolved_path: String,
    },
    /// Node.js built-in module, normalized without leading `node:` (e.g. `"fs"`, `"fs/promises"`).
    NodeBuiltin { specifier: String },
    /// First-class `tsbeam` BEAM/OTP standard library module (`"tsbeam"` or `"tsbeam/*"`).
    TsbeamBuiltin(String),
    /// Erlang/OTP library imported via `"otp:<module>"` (e.g. `module_atom = "lists"`).
    OtpModule { module_atom: String },
    /// Custom `.erl` extern file imported via `"./foo.erl"` or `"erl:<module>"`.
    ErlExtern {
        /// Erlang `-module(Name).` atom name.
        module_atom: String,
        /// Absolute path to the `.erl` file if resolved on disk (for `erlc` compilation).
        source_path: Option<String>,
    },
}

/// Built-in `"sunbeam"` / `"sunbeam/*"` BEAM/OTP standard library module specifiers.
pub const SUNBEAM_BUILTINS: &[&str] = &[
    "sunbeam",
    "sunbeam/gen_server",
    "sunbeam/supervisor",
    "sunbeam/agent",
    "sunbeam/task",
    "sunbeam/ets",
    "sunbeam/registry",
    "sunbeam/process",
    "sunbeam/cluster",
    "sunbeam/hot_reload",
    "sunbeam/pubsub",
    "sunbeam/cache",
    "sunbeam/application",
];

/// Backwards-compatible `"tsbeam"` / `"tsbeam/*"` aliases for `SUNBEAM_BUILTINS`.
pub const TSBEAM_BUILTINS: &[&str] = &[
    "tsbeam",
    "tsbeam/gen_server",
    "tsbeam/supervisor",
    "tsbeam/agent",
    "tsbeam/task",
    "tsbeam/ets",
    "tsbeam/registry",
    "tsbeam/process",
    "tsbeam/cluster",
    "tsbeam/hot_reload",
    "tsbeam/pubsub",
    "tsbeam/cache",
    "tsbeam/application",
];

/// Normalize `"sunbeam"`/`"sunbeam/*"` or legacy `"tsbeam"`/`"tsbeam/*"` specifiers to canonical
/// `"sunbeam"` / `"sunbeam/*"` form, returning `None` if not a valid built-in OTP module.
pub fn normalize_sunbeam_builtin(spec: &str) -> Option<String> {
    if SUNBEAM_BUILTINS.contains(&spec) {
        return Some(spec.to_string());
    }
    if TSBEAM_BUILTINS.contains(&spec) {
        return Some(if spec == "tsbeam" {
            "sunbeam".to_string()
        } else {
            format!("sunbeam{}", &spec["tsbeam".len()..])
        });
    }
    None
}

/// Returns `true` if `spec` is `"sunbeam"`/`"sunbeam/*"` or legacy `"tsbeam"`/`"tsbeam/*"`.
pub fn is_sunbeam_builtin(spec: &str) -> bool {
    SUNBEAM_BUILTINS.contains(&spec) || TSBEAM_BUILTINS.contains(&spec)
}

/// Alias for `is_sunbeam_builtin` (kept for backwards compatibility across workspace crates).
pub fn is_tsbeam_builtin(spec: &str) -> bool {
    is_sunbeam_builtin(spec)
}

/// An external `.erl` file discovered in the project graph that must be compiled with `erlc`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ErlExternFile {
    pub module_atom: String,
    pub source_path: String,
}

/// Deterministically compute the Erlang module atom name for a TS/JS source path.
///
/// Matches `docs/ABI.md` §1.1:
/// `tsbeam$mod$<sanitized_rel_path>_<fnv1a32_hex8>`
pub fn module_atom_name(rel_path: &str) -> String {
    let normalized = rel_path
        .replace('\\', "/")
        .trim_start_matches("./")
        .trim_start_matches('/')
        .to_string();

    // 32-bit FNV-1a hash
    let mut hash: u32 = 0x811c_9dc5;
    for b in normalized.as_bytes() {
        hash ^= *b as u32;
        hash = hash.wrapping_mul(0x0100_0193);
    }

    let mut sanitized = String::with_capacity(normalized.len().min(80));
    for ch in normalized.chars() {
        if sanitized.len() >= 80 {
            break;
        }
        if ch.is_ascii_alphanumeric() || ch == '_' {
            sanitized.push(ch);
        } else {
            sanitized.push('_');
        }
    }
    let trimmed = sanitized.trim_matches('_');
    let stem = if trimmed.is_empty() { "mod" } else { trimmed };

    format!("tsbeam$mod${stem}_{hash:08x}")
}
