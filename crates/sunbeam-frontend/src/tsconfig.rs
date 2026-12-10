//! `tsconfig.json` (JSONC with `extends`) and `package.json` loader.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::FrontendError;

/// Parsed TypeScript compiler options relevant to `sunbeam-frontend`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TsCompilerOptions {
    pub base_url: Option<String>,
    #[serde(default)]
    pub paths: HashMap<String, Vec<String>>,
    pub root_dir: Option<String>,
    pub out_dir: Option<String>,
    /// `"react"`, `"react-jsx"`, `"react-jsxdev"`, `"preserve"`, `"react-native"`
    pub jsx: Option<String>,
    pub jsx_factory: Option<String>,
    pub jsx_fragment_factory: Option<String>,
    pub jsx_import_source: Option<String>,
    pub experimental_decorators: Option<bool>,
    pub emit_decorator_metadata: Option<bool>,
    pub use_define_for_class_fields: Option<bool>,
    pub module: Option<String>,
    pub target: Option<String>,
    pub strict: Option<bool>,
    pub allow_js: Option<bool>,
}

/// Raw JSON shape of a `tsconfig.json` file.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawTsConfig {
    pub extends: Option<ExtendsSpec>,
    #[serde(default)]
    pub compiler_options: TsCompilerOptions,
    pub include: Option<Vec<String>>,
    pub exclude: Option<Vec<String>>,
    pub files: Option<Vec<String>>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
enum ExtendsSpec {
    Single(String),
    Multiple(Vec<String>),
}

/// Resolved, merged `tsconfig.json` configuration.
#[derive(Debug, Clone, Default)]
pub struct TsConfig {
    /// Path to the leaf `tsconfig.json` file, if loaded from disk.
    pub path: Option<PathBuf>,
    /// Directory containing the leaf `tsconfig.json` (or base dir for `baseUrl`/`paths`).
    pub config_dir: PathBuf,
    /// Directory against which `baseUrl` / `paths` were defined (may come from extended config).
    pub paths_base_dir: PathBuf,
    pub compiler_options: TsCompilerOptions,
    pub include: Option<Vec<String>>,
    pub exclude: Option<Vec<String>>,
    pub files: Option<Vec<String>>,
}

impl TsConfig {
    /// Discover the nearest `tsconfig.json` walking upward from `start` (file or directory).
    pub fn discover(start: &Path) -> Option<PathBuf> {
        let mut dir = if start.is_file() {
            start.parent()?.to_path_buf()
        } else {
            start.to_path_buf()
        };
        loop {
            let candidate = dir.join("tsconfig.json");
            if candidate.is_file() {
                return Some(candidate);
            }
            if !dir.pop() {
                return None;
            }
        }
    }

    /// Load and merge a `tsconfig.json` (including recursive `extends`).
    pub fn load(path: &Path) -> Result<Self, FrontendError> {
        let canonical = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        let mut visited = HashSet::new();
        Self::load_inner(&canonical, &mut visited)
    }

    /// Parse a `tsconfig.json` directly from a JSONC string (no `extends` traversal on disk).
    pub fn parse_jsonc(source: &str, config_dir: PathBuf) -> Result<Self, FrontendError> {
        let clean = strip_jsonc(source);
        let raw: RawTsConfig = serde_json::from_str(&clean).map_err(|e| {
            FrontendError::TsConfig(format!("failed to parse tsconfig JSONC: {e}"))
        })?;
        Ok(Self {
            path: None,
            paths_base_dir: config_dir.clone(),
            config_dir,
            compiler_options: raw.compiler_options,
            include: raw.include,
            exclude: raw.exclude,
            files: raw.files,
        })
    }

    fn load_inner(path: &Path, visited: &mut HashSet<PathBuf>) -> Result<Self, FrontendError> {
        if !visited.insert(path.to_path_buf()) {
            return Err(FrontendError::TsConfig(format!(
                "circular tsconfig extends involving {}",
                path.display()
            )));
        }

        let source = std::fs::read_to_string(path).map_err(|e| {
            FrontendError::TsConfig(format!("failed to read {}: {e}", path.display()))
        })?;
        let clean = strip_jsonc(&source);
        let raw: RawTsConfig = serde_json::from_str(&clean).map_err(|e| {
            FrontendError::TsConfig(format!("failed to parse {}: {e}", path.display()))
        })?;

        let config_dir = path
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_else(|| PathBuf::from("."));

        let mut merged = TsConfig {
            path: Some(path.to_path_buf()),
            config_dir: config_dir.clone(),
            paths_base_dir: config_dir.clone(),
            compiler_options: TsCompilerOptions::default(),
            include: None,
            exclude: None,
            files: None,
        };

        if let Some(extends) = raw.extends {
            let bases = match extends {
                ExtendsSpec::Single(s) => vec![s],
                ExtendsSpec::Multiple(v) => v,
            };
            for base_spec in bases {
                if let Some(base_path) = resolve_extends_path(&config_dir, &base_spec) {
                    let base_cfg = Self::load_inner(&base_path, visited)?;
                    merge_tsconfig(&mut merged, base_cfg);
                }
            }
        }

        // Apply child's own fields on top of base configs.
        let child_has_paths_or_base =
            raw.compiler_options.base_url.is_some() || !raw.compiler_options.paths.is_empty();
        if child_has_paths_or_base {
            merged.paths_base_dir = config_dir.clone();
        }
        overlay_compiler_options(&mut merged.compiler_options, raw.compiler_options);
        if raw.include.is_some() {
            merged.include = raw.include;
        }
        if raw.exclude.is_some() {
            merged.exclude = raw.exclude;
        }
        if raw.files.is_some() {
            merged.files = raw.files;
        }
        merged.path = Some(path.to_path_buf());
        merged.config_dir = config_dir;

        Ok(merged)
    }

    /// Resolve the effective `baseUrl` directory if configured.
    pub fn resolved_base_url(&self) -> Option<PathBuf> {
        self.compiler_options
            .base_url
            .as_ref()
            .map(|b| self.paths_base_dir.join(b))
    }

    /// Resolve a `tsconfig.json` `paths` alias pattern (e.g. `"@/*": ["src/*"]`).
    pub fn resolve_path_alias(&self, specifier: &str) -> Vec<PathBuf> {
        let base_dir = self
            .resolved_base_url()
            .unwrap_or_else(|| self.paths_base_dir.clone());
        let mut candidates = Vec::new();

        // Exact match first, then wildcard match with longest prefix.
        if let Some(targets) = self.compiler_options.paths.get(specifier) {
            for target in targets {
                candidates.push(base_dir.join(target));
            }
            return candidates;
        }

        let mut wildcard_matches: Vec<(usize, &str, &Vec<String>)> = Vec::new();
        for (pattern, targets) in &self.compiler_options.paths {
            if let Some((prefix, suffix)) = pattern.split_once('*')
                && specifier.starts_with(prefix)
                && specifier.ends_with(suffix)
                && specifier.len() >= prefix.len() + suffix.len()
            {
                let matched = &specifier[prefix.len()..specifier.len() - suffix.len()];
                wildcard_matches.push((prefix.len(), matched, targets));
            }
        }
        wildcard_matches.sort_by(|a, b| b.0.cmp(&a.0));

        for (_, matched, targets) in wildcard_matches {
            for target in targets {
                let replaced = target.replace('*', matched);
                candidates.push(base_dir.join(replaced));
            }
        }

        candidates
    }
}

fn resolve_extends_path(from_dir: &Path, spec: &str) -> Option<PathBuf> {
    if spec.starts_with('.') || spec.starts_with('/') {
        let raw = from_dir.join(spec);
        let candidates = [
            raw.clone(),
            raw.with_extension("json"),
            raw.join("tsconfig.json"),
        ];
        for c in candidates {
            if c.is_file() {
                return Some(std::fs::canonicalize(&c).unwrap_or(c));
            }
        }
        return None;
    }

    // Search upward in node_modules for package tsconfig.
    let mut dir = from_dir.to_path_buf();
    loop {
        let nm = dir.join("node_modules").join(spec);
        let candidates = [
            nm.clone(),
            nm.with_extension("json"),
            nm.join("tsconfig.json"),
        ];
        for c in candidates {
            if c.is_file() {
                return Some(std::fs::canonicalize(&c).unwrap_or(c));
            }
        }
        if !dir.pop() {
            return None;
        }
    }
}

fn merge_tsconfig(target: &mut TsConfig, base: TsConfig) {
    if base.compiler_options.base_url.is_some() || !base.compiler_options.paths.is_empty() {
        target.paths_base_dir = base.paths_base_dir;
    }
    overlay_compiler_options(&mut target.compiler_options, base.compiler_options);
    if base.include.is_some() {
        target.include = base.include;
    }
    if base.exclude.is_some() {
        target.exclude = base.exclude;
    }
    if base.files.is_some() {
        target.files = base.files;
    }
}

fn overlay_compiler_options(dst: &mut TsCompilerOptions, src: TsCompilerOptions) {
    if src.base_url.is_some() {
        dst.base_url = src.base_url;
    }
    if !src.paths.is_empty() {
        for (k, v) in src.paths {
            dst.paths.insert(k, v);
        }
    }
    if src.root_dir.is_some() {
        dst.root_dir = src.root_dir;
    }
    if src.out_dir.is_some() {
        dst.out_dir = src.out_dir;
    }
    if src.jsx.is_some() {
        dst.jsx = src.jsx;
    }
    if src.jsx_factory.is_some() {
        dst.jsx_factory = src.jsx_factory;
    }
    if src.jsx_fragment_factory.is_some() {
        dst.jsx_fragment_factory = src.jsx_fragment_factory;
    }
    if src.jsx_import_source.is_some() {
        dst.jsx_import_source = src.jsx_import_source;
    }
    if src.experimental_decorators.is_some() {
        dst.experimental_decorators = src.experimental_decorators;
    }
    if src.emit_decorator_metadata.is_some() {
        dst.emit_decorator_metadata = src.emit_decorator_metadata;
    }
    if src.use_define_for_class_fields.is_some() {
        dst.use_define_for_class_fields = src.use_define_for_class_fields;
    }
    if src.module.is_some() {
        dst.module = src.module;
    }
    if src.target.is_some() {
        dst.target = src.target;
    }
    if src.strict.is_some() {
        dst.strict = src.strict;
    }
    if src.allow_js.is_some() {
        dst.allow_js = src.allow_js;
    }
}

/// Minimal `package.json` metadata needed for module format & entry detection.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct PackageJson {
    pub name: Option<String>,
    #[serde(rename = "type")]
    pub package_type: Option<String>,
    pub main: Option<String>,
    pub module: Option<String>,
    pub exports: Option<serde_json::Value>,
    pub imports: Option<serde_json::Value>,
}

impl PackageJson {
    /// Find and load the nearest `package.json` walking upward from `start`.
    pub fn find_nearest(start: &Path) -> Option<(PathBuf, Self)> {
        let mut dir = if start.is_file() {
            start.parent()?.to_path_buf()
        } else {
            start.to_path_buf()
        };
        loop {
            let candidate = dir.join("package.json");
            if candidate.is_file() {
                if let Ok(content) = std::fs::read_to_string(&candidate)
                    && let Ok(pkg) = serde_json::from_str::<PackageJson>(&content)
                {
                    return Some((candidate, pkg));
                }
                return None;
            }
            if !dir.pop() {
                return None;
            }
        }
    }

    pub fn is_esm(&self) -> bool {
        self.package_type.as_deref() == Some("module")
    }
}

/// Strip `//` line comments, `/* ... */` block comments, and trailing commas from JSONC.
pub fn strip_jsonc(input: &str) -> String {
    // Pass 1: strip comments while preserving string literals.
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut no_comments = String::with_capacity(len);
    let mut i = 0;
    let mut in_string = false;

    while i < len {
        let b = bytes[i];
        if in_string {
            let ch = input[i..].chars().next().unwrap();
            no_comments.push(ch);
            i += ch.len_utf8();
            if ch == '\\' && i < len {
                let esc = input[i..].chars().next().unwrap();
                no_comments.push(esc);
                i += esc.len_utf8();
            } else if ch == '"' {
                in_string = false;
            }
            continue;
        }

        if b == b'"' {
            in_string = true;
            no_comments.push('"');
            i += 1;
            continue;
        }

        if b == b'/' && i + 1 < len {
            if bytes[i + 1] == b'/' {
                i += 2;
                while i < len && bytes[i] != b'\n' {
                    i += 1;
                }
                continue;
            }
            if bytes[i + 1] == b'*' {
                i += 2;
                while i + 1 < len && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                    if bytes[i] == b'\n' {
                        no_comments.push('\n');
                    }
                    i += 1;
                }
                i = (i + 2).min(len);
                continue;
            }
        }

        // Preserve UTF-8 characters properly outside strings.
        let ch = input[i..].chars().next().unwrap();
        no_comments.push(ch);
        i += ch.len_utf8();
    }

    // Pass 2: strip trailing commas before `}` or `]`, preserving strings.
    let chars: Vec<char> = no_comments.chars().collect();
    let mut out = String::with_capacity(no_comments.len());
    let mut idx = 0;
    in_string = false;

    while idx < chars.len() {
        let ch = chars[idx];
        if in_string {
            out.push(ch);
            if ch == '\\' && idx + 1 < chars.len() {
                idx += 1;
                out.push(chars[idx]);
            } else if ch == '"' {
                in_string = false;
            }
            idx += 1;
            continue;
        }

        if ch == '"' {
            in_string = true;
            out.push(ch);
            idx += 1;
            continue;
        }

        if ch == ',' {
            let mut lookahead = idx + 1;
            while lookahead < chars.len() && chars[lookahead].is_whitespace() {
                lookahead += 1;
            }
            if lookahead < chars.len() && (chars[lookahead] == '}' || chars[lookahead] == ']') {
                idx += 1;
                continue;
            }
        }

        out.push(ch);
        idx += 1;
    }

    out
}
