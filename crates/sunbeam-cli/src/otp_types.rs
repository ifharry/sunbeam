//! `sunbeam gen-otp-types [-o <outdir>]`: introspect the installed Erlang/OTP 29
//! installation and generate TypeScript `.d.ts` ambient module declarations
//! (`declare module "otp:<mod>" { ... }`) for EVERY OTP library installed in OTP 29.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as FmtWrite;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{Context, Result, bail};
use serde::Serialize;

use crate::erl::find_otp_tool;

/// Metadata for a single discovered OTP module.
#[derive(Debug, Clone, Serialize)]
pub struct OtpModuleInfo {
    pub app: String,
    pub module: String,
    /// Map from Erlang function name -> sorted set of arities.
    pub exports: BTreeMap<String, BTreeSet<u32>>,
}

/// Summary of `gen-otp-types` execution.
#[derive(Debug, Clone, Serialize)]
pub struct OtpTypesSummary {
    pub otp_release: String,
    pub lib_dir: String,
    pub app_count: usize,
    pub module_count: usize,
    pub output_path: String,
    pub files_written: Vec<String>,
}

/// JavaScript/TypeScript reserved keywords that cannot appear directly in `export function <name>`.
fn is_js_reserved(name: &str) -> bool {
    matches!(
        name,
        "await"
            | "break"
            | "case"
            | "catch"
            | "class"
            | "const"
            | "continue"
            | "debugger"
            | "default"
            | "delete"
            | "do"
            | "else"
            | "enum"
            | "export"
            | "extends"
            | "false"
            | "finally"
            | "for"
            | "function"
            | "if"
            | "implements"
            | "import"
            | "in"
            | "instanceof"
            | "interface"
            | "let"
            | "new"
            | "null"
            | "package"
            | "private"
            | "protected"
            | "public"
            | "return"
            | "static"
            | "super"
            | "switch"
            | "this"
            | "throw"
            | "true"
            | "try"
            | "typeof"
            | "var"
            | "void"
            | "while"
            | "with"
            | "yield"
    )
}

/// Check if an Erlang atom is a valid ASCII JS identifier.
fn is_valid_js_ident(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_' || first == '$') {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
}

/// Strip version suffix from OTP app directory name (e.g. `"stdlib-6.2"` -> `"stdlib"`).
fn strip_app_version(app_dir: &str) -> String {
    match app_dir.rsplit_once('-') {
        Some((name, ver)) if ver.chars().next().is_some_and(|c| c.is_ascii_digit()) => {
            name.to_string()
        }
        _ => app_dir.to_string(),
    }
}

/// Introspect the installed Erlang/OTP installation via `erl`.
pub fn introspect_otp() -> Result<(String, String, Vec<OtpModuleInfo>)> {
    let erl = find_otp_tool("erl")?;

    // Output a simple line-based protocol so we don't depend on OTP JSON formatting details:
    //   RELEASE\t<otp_release>
    //   LIBDIR\t<lib_dir>
    //   MOD\t<app>\t<mod>\t<fn1>/<a1>,<fn2>/<a2>,...
    let eval_code = r#"
Release = erlang:system_info(otp_release),
LibDir = code:lib_dir(),
io:format("RELEASE\t~s~n", [Release]),
io:format("LIBDIR\t~s~n", [LibDir]),

FormatExports = fun(Exps) ->
    Filtered = [{F, A} || {F, A} <- Exps, F =/= module_info],
    lists:join(",", [io_lib:format("~s/~B", [atom_to_list(F), A]) || {F, A} <- Filtered])
end,

%% 1. Scan all lib/*/ebin/*.beam files
Beams = lists:sort(filelib:wildcard(filename:join([LibDir, "*", "ebin", "*.beam"]))),
Preloaded = sets:from_list(erlang:pre_loaded()),
Seen = lists:foldl(fun(BeamPath, Acc) ->
    Parts = filename:split(BeamPath),
    AppDir = lists:nth(length(Parts) - 2, Parts),
    case beam_lib:chunks(BeamPath, [exports]) of
        {ok, {Mod, [{exports, ChunkExps}]}} ->
            Exps = case sets:is_element(Mod, Preloaded) of
                true -> Mod:module_info(exports);
                false -> ChunkExps
            end,
            io:format("MOD\t~s\t~s\t~s~n", [AppDir, atom_to_list(Mod), FormatExports(Exps)]),
            sets:add_element(Mod, Acc);
        _ ->
            Acc
    end
end, sets:new(), Beams),

%% 2. Ensure all preloaded modules (e.g. erlang, erts_internal, prim_*) are included
lists:foreach(fun(Mod) ->
    case sets:is_element(Mod, Seen) of
        true -> ok;
        false ->
            Exps = Mod:module_info(exports),
            io:format("MOD\terts\t~s\t~s~n", [atom_to_list(Mod), FormatExports(Exps)])
    end
end, lists:sort(erlang:pre_loaded())),

halt(0).
"#;

    let output = Command::new(&erl)
        .arg("-noshell")
        .arg("-eval")
        .arg(eval_code)
        .output()
        .with_context(|| format!("failed to run {}", erl.display()))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        bail!("OTP introspection via `erl` failed: {}", stderr.trim());
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let mut release = String::from("unknown");
    let mut lib_dir = String::new();
    let mut modules_by_name: BTreeMap<String, OtpModuleInfo> = BTreeMap::new();

    for line in stdout.lines() {
        if let Some(val) = line.strip_prefix("RELEASE\t") {
            release = val.trim().to_string();
        } else if let Some(val) = line.strip_prefix("LIBDIR\t") {
            lib_dir = val.trim().to_string();
        } else if let Some(rest) = line.strip_prefix("MOD\t") {
            let mut parts = rest.splitn(3, '\t');
            let Some(app_dir) = parts.next() else {
                continue;
            };
            let Some(mod_name) = parts.next() else {
                continue;
            };
            let exports_str = parts.next().unwrap_or("");
            let app = strip_app_version(app_dir);

            let entry = modules_by_name
                .entry(mod_name.to_string())
                .or_insert_with(|| OtpModuleInfo {
                    app,
                    module: mod_name.to_string(),
                    exports: BTreeMap::new(),
                });

            if !exports_str.is_empty() {
                for item in exports_str.split(',') {
                    if let Some((fname, arity_str)) = item.rsplit_once('/') {
                        if let Ok(arity) = arity_str.parse::<u32>() {
                            entry
                                .exports
                                .entry(fname.to_string())
                                .or_default()
                                .insert(arity);
                        }
                    }
                }
            }
        }
    }

    let modules: Vec<OtpModuleInfo> = modules_by_name.into_values().collect();
    if modules.is_empty() {
        bail!("OTP introspection discovered 0 modules under {lib_dir}");
    }

    Ok((release, lib_dir, modules))
}

/// Emit TypeScript ambient declarations for `"otp:interop"` and core OTP interop types.
fn render_interop_dts(otp_release: &str) -> String {
    format!(
        r#"// Auto-generated by `sunbeam gen-otp-types` for Erlang/OTP {otp_release}
// Core Erlang/OTP interop types and `otp:interop` module declaration.

export interface OtpAtom {{
  readonly __otpAtom: true;
  readonly value: string;
  toString(): string;
}}

export interface OtpTuple<T extends readonly any[] = any[]> extends Iterable<any> {{
  readonly __otpTuple: true;
  readonly length: number;
  readonly [index: number]: any;
  toArray(): T;
  toErlang(): this;
}}

export interface OtpCharlist {{
  readonly __otpCharlist: true;
  toString(): string;
}}

export interface OtpBinary {{
  readonly __otpBinary: true;
  readonly length: number;
}}

export interface OtpList<T = any> extends Iterable<T> {{
  readonly __otpList: true;
}}

export type OtpPid = {{ readonly __otpPid: unique symbol }};
export type OtpRef = {{ readonly __otpRef: unique symbol }};
export type OtpPort = {{ readonly __otpPort: unique symbol }};

declare module "otp:interop" {{
  export function atom(name: string): OtpAtom;
  export function tuple<T extends any[]>(...elements: T): OtpTuple<T>;
  export function charlist(str: string): OtpCharlist;
  export function binary(data: string | Uint8Array | number[]): OtpBinary;
  export function list<T = any>(...elements: T[]): OtpList<T>;
  export function isTuple(val: unknown): val is OtpTuple;
  export function isAtom(val: unknown): val is OtpAtom;
  export function isPid(val: unknown): val is OtpPid;
  export function isRef(val: unknown): val is OtpRef;
  export function toErlang(val: any): any;
  export function fromErlang(val: any): any;
  export function self(): OtpPid;
  export function send(pid: OtpPid, msg: any): any;
  export function receive(timeoutMs?: number): any;
  export function spawn(fn: () => any): OtpPid;
  export function spawnLink(fn: () => any): OtpPid;
  export function listModules(): string[];
  const _default: {{
    atom: typeof atom;
    tuple: typeof tuple;
    charlist: typeof charlist;
    binary: typeof binary;
    list: typeof list;
    isTuple: typeof isTuple;
    isAtom: typeof isAtom;
    isPid: typeof isPid;
    isRef: typeof isRef;
    toErlang: typeof toErlang;
    fromErlang: typeof fromErlang;
    self: typeof self;
    send: typeof send;
    receive: typeof receive;
    spawn: typeof spawn;
    spawnLink: typeof spawnLink;
    listModules: typeof listModules;
  }};
  export default _default;
}}
"#
    )
}

/// Format parameter list for a given arity (e.g. `arg0: any, arg1: any`).
fn format_params(arity: u32) -> String {
    (0..arity)
        .map(|i| format!("arg{i}: any"))
        .collect::<Vec<_>>()
        .join(", ")
}

/// Format a string as a JSON/TS string literal for property keys.
fn quote_ts_string(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| format!("\"{s}\""))
}

/// Render a single `declare module "otp:<mod>" { ... }` block.
fn render_module_dts(info: &OtpModuleInfo) -> String {
    let mut out = String::new();
    let _ = writeln!(
        out,
        "declare module {} {{",
        quote_ts_string(&format!("otp:{}", info.module))
    );

    let mut reserved_exports: Vec<(String, String, Vec<u32>)> = Vec::new();
    let mut default_props: Vec<(String, Vec<u32>)> = Vec::new();

    for (fname, arities) in &info.exports {
        let arity_list: Vec<u32> = arities.iter().copied().collect();
        default_props.push((fname.clone(), arity_list.clone()));

        if is_valid_js_ident(fname) && !is_js_reserved(fname) {
            for &arity in &arity_list {
                let _ = writeln!(out, "  export function {fname}({}): any;", format_params(arity));
            }
        } else if is_valid_js_ident(fname) {
            // JS keyword (e.g. `delete`, `catch`, `in`, `default`): declare alias & re-export
            let alias = format!("__otp_{fname}");
            reserved_exports.push((alias, fname.clone(), arity_list));
        }
    }

    for (alias, export_name, arities) in &reserved_exports {
        for &arity in arities {
            let _ = writeln!(
                out,
                "  function {alias}({}): any;",
                format_params(arity)
            );
        }
        let _ = writeln!(out, "  export {{ {alias} as {export_name} }};");
    }

    // Export a default namespace object containing all functions (including non-identifier operators)
    let _ = writeln!(out, "  const _default: {{");
    for (fname, arities) in &default_props {
        let key = if is_valid_js_ident(fname) {
            fname.clone()
        } else {
            quote_ts_string(fname)
        };
        if arities.len() == 1 {
            let _ = writeln!(
                out,
                "    readonly {key}: ({}) => any;",
                format_params(arities[0])
            );
        } else {
            let overloads = arities
                .iter()
                .map(|&a| format!("(({}) => any)", format_params(a)))
                .collect::<Vec<_>>()
                .join(" & ");
            let _ = writeln!(out, "    readonly {key}: {overloads};");
        }
    }
    let _ = writeln!(out, "    readonly [key: string]: (...args: any[]) => any;");
    let _ = writeln!(out, "  }};");
    let _ = writeln!(out, "  export default _default;");
    let _ = writeln!(out, "}}");
    out
}

/// Generate TypeScript `.d.ts` declarations for all installed OTP 29 libraries.
///
/// - If `out_path` ends with `.d.ts`, writes a single combined `.d.ts` file.
/// - Otherwise treats `out_path` as a directory and writes:
///   - `otp-interop.d.ts`
///   - `<app>.d.ts` for each OTP application
///   - `index.d.ts` referencing all generated files
///   - `otp-manifest.json` listing OTP release, module count, and every module
pub fn generate_otp_types(out_path: &Path) -> Result<OtpTypesSummary> {
    let (otp_release, lib_dir, modules) = introspect_otp()?;

    let mut by_app: BTreeMap<String, Vec<OtpModuleInfo>> = BTreeMap::new();
    for m in &modules {
        by_app.entry(m.app.clone()).or_default().push(m.clone());
    }

    let is_single_file = out_path
        .file_name()
        .and_then(|s| s.to_str())
        .is_some_and(|s| s.ends_with(".d.ts"));

    let mut files_written = Vec::new();

    if is_single_file {
        if let Some(parent) = out_path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let mut combined = render_interop_dts(&otp_release);
        for (app, app_mods) in &by_app {
            let _ = writeln!(
                combined,
                "\n// ============================================================================"
            );
            let _ = writeln!(
                combined,
                "// OTP Application: {app} ({} modules)",
                app_mods.len()
            );
            let _ = writeln!(
                combined,
                "// ============================================================================\n"
            );
            for m in app_mods {
                combined.push_str(&render_module_dts(m));
                combined.push('\n');
            }
        }
        std::fs::write(out_path, combined)
            .with_context(|| format!("failed to write {}", out_path.display()))?;
        files_written.push(out_path.display().to_string());
    } else {
        std::fs::create_dir_all(out_path)
            .with_context(|| format!("failed to create {}", out_path.display()))?;

        // 1. otp-interop.d.ts
        let interop_file = out_path.join("otp-interop.d.ts");
        std::fs::write(&interop_file, render_interop_dts(&otp_release))?;
        files_written.push(interop_file.display().to_string());

        // 2. Per-application .d.ts files
        let mut index_buf = format!(
            "// Auto-generated by `sunbeam gen-otp-types` for Erlang/OTP {otp_release}\n\
             // Covers {} OTP modules across {} applications + `otp:interop`.\n\n\
             /// <reference path=\"./otp-interop.d.ts\" />\n",
            modules.len(),
            by_app.len()
        );

        for (app, app_mods) in &by_app {
            let mut app_buf = format!(
                "// Auto-generated by `sunbeam gen-otp-types` for Erlang/OTP {otp_release}\n\
                 // OTP Application: {app} ({} modules)\n\n",
                app_mods.len()
            );
            for m in app_mods {
                app_buf.push_str(&render_module_dts(m));
                app_buf.push('\n');
            }
            let app_filename = format!("{app}.d.ts");
            let app_file: PathBuf = out_path.join(&app_filename);
            std::fs::write(&app_file, app_buf)?;
            files_written.push(app_file.display().to_string());
            let _ = writeln!(index_buf, "/// <reference path=\"./{app_filename}\" />");
        }

        // 3. index.d.ts
        let index_file = out_path.join("index.d.ts");
        std::fs::write(&index_file, index_buf)?;
        files_written.push(index_file.display().to_string());

        // 4. otp-manifest.json
        #[derive(Serialize)]
        struct Manifest<'a> {
            otp_release: &'a str,
            lib_dir: &'a str,
            app_count: usize,
            module_count: usize,
            modules: Vec<&'a str>,
        }
        let manifest = Manifest {
            otp_release: &otp_release,
            lib_dir: &lib_dir,
            app_count: by_app.len(),
            module_count: modules.len(),
            modules: modules.iter().map(|m| m.module.as_str()).collect(),
        };
        let manifest_file = out_path.join("otp-manifest.json");
        std::fs::write(&manifest_file, serde_json::to_string_pretty(&manifest)?)?;
        files_written.push(manifest_file.display().to_string());
    }

    Ok(OtpTypesSummary {
        otp_release,
        lib_dir,
        app_count: by_app.len(),
        module_count: modules.len(),
        output_path: out_path.display().to_string(),
        files_written,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_introspect_otp_discovers_all_libraries() {
        let (release, _lib_dir, modules) = introspect_otp().expect("introspect OTP");
        assert!(!release.is_empty());
        assert!(
            modules.len() > 1000,
            "expected >1000 OTP modules, got {}",
            modules.len()
        );
        let names: BTreeSet<&str> = modules.iter().map(|m| m.module.as_str()).collect();
        for required in [
            "erlang",
            "lists",
            "maps",
            "ets",
            "crypto",
            "math",
            "string",
            "binary",
            "json",
            "timer",
            "queue",
            "sets",
            "calendar",
            "rand",
            "os",
            "gen_server",
        ] {
            assert!(names.contains(required), "missing OTP module: {required}");
        }
    }

    #[test]
    fn test_generate_otp_types_dir_and_single_file() {
        let tmp = std::env::temp_dir().join(format!("sunbeam_otp_types_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);

        let dir_out = tmp.join("types");
        let summary = generate_otp_types(&dir_out).expect("generate dir");
        assert!(summary.module_count > 1000);
        assert!(dir_out.join("index.d.ts").is_file());
        assert!(dir_out.join("otp-interop.d.ts").is_file());
        assert!(dir_out.join("stdlib.d.ts").is_file());
        assert!(dir_out.join("erts.d.ts").is_file());
        assert!(dir_out.join("otp-manifest.json").is_file());

        let stdlib_dts = std::fs::read_to_string(dir_out.join("stdlib.d.ts")).unwrap();
        assert!(stdlib_dts.contains("declare module \"otp:lists\""));
        assert!(stdlib_dts.contains("export function map(arg0: any, arg1: any): any;"));
        // `delete` is a JS reserved word -> must be exported via alias
        assert!(stdlib_dts.contains("export { __otp_delete as delete };"));

        let single_out = tmp.join("all-otp.d.ts");
        let single_summary = generate_otp_types(&single_out).expect("generate single file");
        assert_eq!(single_summary.module_count, summary.module_count);
        assert!(single_out.is_file());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
