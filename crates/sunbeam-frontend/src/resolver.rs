//! Module resolution for `sunbeam-frontend`.
//!
//! Classifies and resolves every import/require specifier into the 4 `sunbeam_ir::ImportSource`
//! variants:
//! 1. `NodeBuiltin` (`node:<name>` and bare Node.js stdlib names)
//! 2. `OtpModule` (`otp:<module>`)
//! 3. `ErlExtern` (`*.erl` files and `erl:<module>`)
//! 4. `Relative` (relative & package TS/JS/JSON files, including `.js` -> `.ts` ESM remapping,
//!    `tsconfig.json` `paths`/`baseUrl`, and `package.json` `exports`/`imports`/`main`/`module`).

use std::path::{Path, PathBuf};

use oxc_resolver::{ResolveOptions, Resolver, TsconfigDiscovery, TsconfigOptions, TsconfigReferences};
use sunbeam_ir::{ImportSource, SUNBEAM_BUILTINS, module_atom_name, normalize_sunbeam_builtin};

use crate::FrontendError;
use crate::tsconfig::TsConfig;

/// Exhaustive list of Node.js standard library bare module specifiers.
pub const NODE_BUILTINS: &[&str] = &[
    "assert",
    "assert/strict",
    "async_hooks",
    "buffer",
    "child_process",
    "cluster",
    "console",
    "constants",
    "crypto",
    "dgram",
    "diagnostics_channel",
    "dns",
    "dns/promises",
    "domain",
    "events",
    "fs",
    "fs/promises",
    "http",
    "http2",
    "https",
    "inspector",
    "inspector/promises",
    "module",
    "net",
    "os",
    "path",
    "path/posix",
    "path/win32",
    "perf_hooks",
    "process",
    "punycode",
    "querystring",
    "readline",
    "readline/promises",
    "repl",
    "sea",
    "sqlite",
    "stream",
    "stream/consumers",
    "stream/promises",
    "stream/web",
    "string_decoder",
    "sys",
    "test",
    "test/reporters",
    "timers",
    "timers/promises",
    "tls",
    "trace_events",
    "tty",
    "url",
    "util",
    "util/types",
    "v8",
    "vm",
    "wasi",
    "worker_threads",
    "zlib",
];

/// Returns `true` if `specifier` is a Node.js built-in module (with or without `node:` prefix).
pub fn is_node_builtin(specifier: &str) -> bool {
    if specifier.starts_with("node:") {
        return true;
    }
    NODE_BUILTINS.binary_search(&specifier).is_ok()
}

/// Normalize a Node.js built-in specifier by stripping any leading `node:` prefix.
pub fn normalize_node_specifier(specifier: &str) -> Option<String> {
    if let Some(rest) = specifier.strip_prefix("node:") {
        return Some(rest.to_string());
    }
    if NODE_BUILTINS.binary_search(&specifier).is_ok() {
        return Some(specifier.to_string());
    }
    None
}

/// Extract the Erlang module name from `-module(Name).` or `-module('Name').` in `.erl` source,
/// falling back to the file stem.
pub fn extract_erl_module_name(erl_source: &str, path: &Path) -> String {
    if let Some(parsed) = parse_erl_module_attr(erl_source) {
        return parsed;
    }
    path.file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("extern_mod")
        .to_string()
}

fn parse_erl_module_attr(source: &str) -> Option<String> {
    // Strip `%` line comments line-by-line, then look for `-module(...)`.
    let mut cleaned = String::with_capacity(source.len());
    for line in source.lines() {
        let mut in_single = false;
        let mut in_double = false;
        let mut prev_escape = false;
        for ch in line.chars() {
            if prev_escape {
                cleaned.push(ch);
                prev_escape = false;
                continue;
            }
            if ch == '\\' && (in_single || in_double) {
                cleaned.push(ch);
                prev_escape = true;
                continue;
            }
            if ch == '\'' && !in_double {
                in_single = !in_single;
                cleaned.push(ch);
                continue;
            }
            if ch == '"' && !in_single {
                in_double = !in_double;
                cleaned.push(ch);
                continue;
            }
            if ch == '%' && !in_single && !in_double {
                break;
            }
            cleaned.push(ch);
        }
        cleaned.push('\n');
    }

    let bytes = cleaned.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'-' {
            let mut j = i + 1;
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if cleaned[j..].starts_with("module") {
                let after_kw = j + "module".len();
                let mut k = after_kw;
                while k < bytes.len() && bytes[k].is_ascii_whitespace() {
                    k += 1;
                }
                if k < bytes.len() && bytes[k] == b'(' {
                    k += 1;
                    while k < bytes.len() && bytes[k].is_ascii_whitespace() {
                        k += 1;
                    }
                    if k < bytes.len() && bytes[k] == b'\'' {
                        // Quoted Erlang atom: -module('foo_bar').
                        k += 1;
                        let start = k;
                        while k < bytes.len() && bytes[k] != b'\'' {
                            if bytes[k] == b'\\' && k + 1 < bytes.len() {
                                k += 2;
                            } else {
                                k += 1;
                            }
                        }
                        if k < bytes.len() {
                            return Some(cleaned[start..k].to_string());
                        }
                    } else {
                        // Unquoted Erlang atom: [a-z][a-zA-Z0-9_@]*
                        let start = k;
                        while k < bytes.len()
                            && (bytes[k].is_ascii_alphanumeric()
                                || bytes[k] == b'_'
                                || bytes[k] == b'@')
                        {
                            k += 1;
                        }
                        if k > start {
                            return Some(cleaned[start..k].to_string());
                        }
                    }
                }
            }
        }
        i += 1;
    }

    None
}

/// Resolution output including the IR `ImportSource` and (if local TS/JS) the canonical disk path.
#[derive(Debug, Clone)]
pub struct ResolvedImport {
    pub source: ImportSource,
    /// Absolute canonical file path on disk when `source` is `ImportSource::Relative`.
    pub file_path: Option<PathBuf>,
}

/// Project-aware module resolver backed by `oxc_resolver` + custom `otp:` / `node:` / `.erl` rules.
pub struct ModuleResolver {
    project_root: PathBuf,
    tsconfig: Option<TsConfig>,
    oxc_esm: Resolver,
    oxc_cjs: Resolver,
}

impl ModuleResolver {
    pub fn new(project_root: PathBuf, tsconfig: Option<TsConfig>) -> Self {
        let project_root =
            std::fs::canonicalize(&project_root).unwrap_or_else(|_| project_root.clone());

        let ts_discovery = match tsconfig.as_ref().and_then(|c| c.path.clone()) {
            Some(cfg_path) => TsconfigDiscovery::Manual(TsconfigOptions {
                config_file: cfg_path,
                references: TsconfigReferences::Auto,
            }),
            None => TsconfigDiscovery::Auto,
        };

        let esm_options = ResolveOptions {
            tsconfig: Some(ts_discovery),
            extensions: vec![
                ".ts".into(),
                ".tsx".into(),
                ".mts".into(),
                ".cts".into(),
                ".js".into(),
                ".jsx".into(),
                ".mjs".into(),
                ".cjs".into(),
                ".json".into(),
            ],
            extension_alias: vec![
                (
                    ".js".into(),
                    vec![".ts".into(), ".tsx".into(), ".js".into(), ".jsx".into()],
                ),
                (
                    ".jsx".into(),
                    vec![".tsx".into(), ".jsx".into(), ".ts".into(), ".js".into()],
                ),
                (".mjs".into(), vec![".mts".into(), ".mjs".into()]),
                (".cjs".into(), vec![".cts".into(), ".cjs".into()]),
            ],
            condition_names: vec![
                "sunbeam".into(),
                "node".into(),
                "import".into(),
                "require".into(),
                "default".into(),
            ],
            main_fields: vec!["module".into(), "main".into()],
            main_files: vec!["index".into()],
            builtin_modules: false,
            ..ResolveOptions::default()
        };

        let mut cjs_options = esm_options.clone();
        cjs_options.condition_names = vec![
            "sunbeam".into(),
            "node".into(),
            "require".into(),
            "default".into(),
        ];
        cjs_options.main_fields = vec!["main".into(), "module".into()];

        let oxc_esm = Resolver::new(esm_options);
        let oxc_cjs = oxc_esm.clone_with_options(cjs_options);

        Self {
            project_root,
            tsconfig,
            oxc_esm,
            oxc_cjs,
        }
    }

    pub fn project_root(&self) -> &Path {
        &self.project_root
    }

    pub fn tsconfig(&self) -> Option<&TsConfig> {
        self.tsconfig.as_ref()
    }

    /// Compute the deterministic `module_atom` (hashed from project-relative path) and canonical
    /// absolute path string (used for `__filename`, `__dirname`, `import.meta.url`, `require.resolve`).
    pub fn module_identity(&self, file_path: &Path) -> (String, String) {
        let canonical = std::fs::canonicalize(file_path).unwrap_or_else(|_| file_path.to_path_buf());
        let rel = canonical
            .strip_prefix(&self.project_root)
            .unwrap_or(&canonical);
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        let atom = module_atom_name(&rel_str);
        let canon_str = canonical.to_string_lossy().replace('\\', "/");
        (atom, canon_str)
    }

    /// Resolve an ESM `import` / `export ... from` specifier originating from `importer_file`.
    pub fn resolve(
        &self,
        importer_file: &Path,
        specifier: &str,
    ) -> Result<ResolvedImport, FrontendError> {
        self.resolve_with_mode(importer_file, specifier, false)
    }

    /// Resolve a CommonJS `require(...)` / `require.resolve(...)` specifier originating from
    /// `importer_file` (prioritizing `"require"` export conditions and `"main"` package field).
    pub fn resolve_cjs(
        &self,
        importer_file: &Path,
        specifier: &str,
    ) -> Result<ResolvedImport, FrontendError> {
        self.resolve_with_mode(importer_file, specifier, true)
    }

    fn resolve_with_mode(
        &self,
        importer_file: &Path,
        specifier: &str,
        is_cjs: bool,
    ) -> Result<ResolvedImport, FrontendError> {
        // 1. OTP library bindings: "otp:<module>"
        if let Some(otp_mod) = specifier.strip_prefix("otp:") {
            if otp_mod.is_empty() {
                return Err(FrontendError::Resolve {
                    specifier: specifier.to_string(),
                    from: importer_file.display().to_string(),
                    reason: "empty otp: module name".to_string(),
                });
            }
            return Ok(ResolvedImport {
                source: ImportSource::OtpModule {
                    module_atom: otp_mod.to_string(),
                },
                file_path: None,
            });
        }

        // 2. Erlang extern by bare name: "erl:<module>"
        if let Some(erl_mod) = specifier.strip_prefix("erl:") {
            if erl_mod.is_empty() {
                return Err(FrontendError::Resolve {
                    specifier: specifier.to_string(),
                    from: importer_file.display().to_string(),
                    reason: "empty erl: module name".to_string(),
                });
            }
            return Ok(ResolvedImport {
                source: ImportSource::ErlExtern {
                    module_atom: erl_mod.to_string(),
                    source_path: None,
                },
                file_path: None,
            });
        }

        // 3. First-class `sunbeam` BEAM/OTP standard library ("sunbeam", "sunbeam/*", and
        // backwards-compatible "sunbeam", "sunbeam/*" aliases)
        if let Some(canonical) = normalize_sunbeam_builtin(specifier) {
            return Ok(ResolvedImport {
                source: ImportSource::SunbeamBuiltin(canonical),
                file_path: None,
            });
        }
        if specifier.starts_with("sunbeam/") || specifier.starts_with("sunbeam/") {
            return Err(FrontendError::Resolve {
                specifier: specifier.to_string(),
                from: importer_file.display().to_string(),
                reason: format!(
                    "unknown sunbeam built-in module; available modules: {}",
                    SUNBEAM_BUILTINS.join(", ")
                ),
            });
        }

        // 4. Node.js standard library built-ins ("node:*" or bare stdlib names)
        if let Some(norm) = normalize_node_specifier(specifier) {
            return Ok(ResolvedImport {
                source: ImportSource::NodeBuiltin { specifier: norm },
                file_path: None,
            });
        }

        let importer_dir = importer_file
            .parent()
            .unwrap_or_else(|| Path::new("."));

        // 4. Erlang extern source file ("./foo.erl", "../erl/bar.erl", or tsconfig path to *.erl)
        if specifier.ends_with(".erl") {
            let resolved_erl = self.resolve_erl_path(importer_dir, specifier).ok_or_else(|| {
                FrontendError::Resolve {
                    specifier: specifier.to_string(),
                    from: importer_file.display().to_string(),
                    reason: "Erlang extern file not found".to_string(),
                }
            })?;
            let erl_src = std::fs::read_to_string(&resolved_erl).map_err(|e| {
                FrontendError::Resolve {
                    specifier: specifier.to_string(),
                    from: importer_file.display().to_string(),
                    reason: format!("failed to read {}: {e}", resolved_erl.display()),
                }
            })?;
            let module_atom = extract_erl_module_name(&erl_src, &resolved_erl);
            return Ok(ResolvedImport {
                source: ImportSource::ErlExtern {
                    module_atom,
                    source_path: Some(resolved_erl.to_string_lossy().into_owned()),
                },
                file_path: None,
            });
        }

        // 5. Relative / package / tsconfig-aliased TS/JS/JSON module via oxc_resolver
        let oxc_resolver = if is_cjs { &self.oxc_cjs } else { &self.oxc_esm };
        let res = oxc_resolver
            .resolve(importer_dir, specifier)
            .or_else(|_| {
                let fallback = if is_cjs { &self.oxc_esm } else { &self.oxc_cjs };
                fallback.resolve(importer_dir, specifier)
            });
        if let Ok(res) = res {
            let full_path = res.full_path();
            let canonical = std::fs::canonicalize(&full_path).unwrap_or(full_path);
            let (module_atom, resolved_path) = self.module_identity(&canonical);
            return Ok(ResolvedImport {
                source: ImportSource::Relative {
                    module_atom,
                    resolved_path,
                },
                file_path: Some(canonical),
            });
        }

        // 6. Fallback: manual tsconfig paths / baseUrl resolution (useful when tsconfig is in-memory)
        if let Some(tsconfig) = &self.tsconfig {
            for candidate_base in tsconfig.resolve_path_alias(specifier) {
                if let Some(found) = try_resolve_file_with_extensions(&candidate_base) {
                    let canonical = std::fs::canonicalize(&found).unwrap_or(found);
                    let (module_atom, resolved_path) = self.module_identity(&canonical);
                    return Ok(ResolvedImport {
                        source: ImportSource::Relative {
                            module_atom,
                            resolved_path,
                        },
                        file_path: Some(canonical),
                    });
                }
            }
            if let Some(base_url) = tsconfig.resolved_base_url() {
                let candidate_base = base_url.join(specifier);
                if let Some(found) = try_resolve_file_with_extensions(&candidate_base) {
                    let canonical = std::fs::canonicalize(&found).unwrap_or(found);
                    let (module_atom, resolved_path) = self.module_identity(&canonical);
                    return Ok(ResolvedImport {
                        source: ImportSource::Relative {
                            module_atom,
                            resolved_path,
                        },
                        file_path: Some(canonical),
                    });
                }
            }
        }

        Err(FrontendError::Resolve {
            specifier: specifier.to_string(),
            from: importer_file.display().to_string(),
            reason: "module could not be resolved".to_string(),
        })
    }

    fn resolve_erl_path(&self, importer_dir: &Path, specifier: &str) -> Option<PathBuf> {
        let direct = importer_dir.join(specifier);
        if direct.is_file() {
            return Some(std::fs::canonicalize(&direct).unwrap_or(direct));
        }
        if let Some(tsconfig) = &self.tsconfig {
            for candidate in tsconfig.resolve_path_alias(specifier) {
                if candidate.is_file() {
                    return Some(std::fs::canonicalize(&candidate).unwrap_or(candidate));
                }
            }
            if let Some(base_url) = tsconfig.resolved_base_url() {
                let candidate = base_url.join(specifier);
                if candidate.is_file() {
                    return Some(std::fs::canonicalize(&candidate).unwrap_or(candidate));
                }
            }
        }
        None
    }
}

fn try_resolve_file_with_extensions(base: &Path) -> Option<PathBuf> {
    if base.is_file() {
        return Some(base.to_path_buf());
    }
    // ESM .js -> .ts / .tsx remapping
    if let Some(ext) = base.extension().and_then(|e| e.to_str()) {
        let remapped: &[&str] = match ext {
            "js" => &["ts", "tsx", "js", "jsx"],
            "jsx" => &["tsx", "jsx", "ts", "js"],
            "mjs" => &["mts", "mjs"],
            "cjs" => &["cts", "cjs"],
            _ => &[],
        };
        for new_ext in remapped {
            let p = base.with_extension(new_ext);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    const EXTS: &[&str] = &[
        "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "json",
    ];
    for ext in EXTS {
        let mut os = base.as_os_str().to_os_string();
        os.push(".");
        os.push(ext);
        let p = PathBuf::from(os);
        if p.is_file() {
            return Some(p);
        }
    }
    if base.is_dir() {
        for ext in EXTS {
            let idx = base.join(format!("index.{ext}"));
            if idx.is_file() {
                return Some(idx);
            }
        }
    }
    None
}
