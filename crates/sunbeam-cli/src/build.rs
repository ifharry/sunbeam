//! Project entry resolution, `sunbeam build`, `sunbeam run`, and `sunbeam check` orchestration.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use serde::Serialize;
use sunbeam_frontend::FrontendOptions;
use sunbeam_ir::IrProject;

use crate::erl::{
    ErlRunOptions, collect_erl_sources, compile_erl_files, compile_runtime, escape_erlang_atom,
    run_beam_entry,
};

/// JSON manifest written to `<out-dir>/sunbeam-manifest.json` on `sunbeam build`.
#[derive(Debug, Serialize)]
pub struct BuildManifest {
    pub entry_file: String,
    pub entry_module: String,
    pub out_dir: String,
    pub runtime_dir: Option<String>,
    pub modules: Vec<CompiledModuleEntry>,
    pub erl_externs: Vec<CompiledExternEntry>,
}

#[derive(Debug, Serialize)]
pub struct CompiledModuleEntry {
    pub source_path: String,
    pub module_atom: String,
    pub beam_file: String,
}

#[derive(Debug, Serialize)]
pub struct CompiledExternEntry {
    pub module_atom: String,
    pub source_path: String,
    pub beam_file: String,
}

/// Result returned by `build_project`.
pub struct BuildOutput {
    pub entry_file: PathBuf,
    pub project: IrProject,
    pub out_dir: PathBuf,
    pub runtime_dir: Option<PathBuf>,
    pub ts_beams: Vec<PathBuf>,
    pub extern_beams: Vec<PathBuf>,
}

/// Resolve an `<entry-or-dir>` CLI path to a concrete TypeScript/JavaScript entrypoint file.
pub fn resolve_entry_file(entry_or_dir: &Path) -> Result<PathBuf> {
    if entry_or_dir.is_file() {
        return Ok(entry_or_dir
            .canonicalize()
            .unwrap_or_else(|_| entry_or_dir.to_path_buf()));
    }

    if entry_or_dir.is_dir() {
        // 1. Check package.json `module` / `main`
        let pkg_path = entry_or_dir.join("package.json");
        if pkg_path.is_file() {
            if let Ok(raw) = std::fs::read_to_string(&pkg_path) {
                if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) {
                    for key in ["module", "main"] {
                        if let Some(field) = val.get(key).and_then(|v| v.as_str()) {
                            let candidate = entry_or_dir.join(field);
                            if candidate.is_file() {
                                return Ok(candidate.canonicalize().unwrap_or(candidate));
                            }
                            for ext in ["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"] {
                                let with_ext = entry_or_dir.join(format!("{field}.{ext}"));
                                if with_ext.is_file() {
                                    return Ok(with_ext.canonicalize().unwrap_or(with_ext));
                                }
                            }
                        }
                    }
                }
            }
        }

        // 2. Standard entry filenames
        for rel in [
            "src/index.ts",
            "src/main.ts",
            "index.ts",
            "main.ts",
            "src/index.tsx",
            "index.tsx",
            "src/index.mts",
            "index.mts",
            "src/index.js",
            "src/main.js",
            "index.js",
            "main.js",
        ] {
            let candidate = entry_or_dir.join(rel);
            if candidate.is_file() {
                return Ok(candidate.canonicalize().unwrap_or(candidate));
            }
        }

        bail!(
            "directory `{}` does not contain a recognizable entrypoint (checked package.json, src/index.ts, index.ts, main.ts, ...)",
            entry_or_dir.display()
        );
    }

    bail!("entry path does not exist: {}", entry_or_dir.display());
}

/// Build `FrontendOptions` from CLI flags.
pub fn make_frontend_options(tsconfig: Option<PathBuf>) -> FrontendOptions {
    FrontendOptions {
        project_root: None,
        tsconfig_path: tsconfig,
        tsconfig: None,
    }
}

/// Run `sunbeam check`: parse, transform, resolve, and validate IR without emitting `.beam` files.
pub fn check_project(entry_or_dir: &Path, tsconfig: Option<PathBuf>) -> Result<IrProject> {
    let entry_file = resolve_entry_file(entry_or_dir)?;
    let opts = make_frontend_options(tsconfig);
    let project = sunbeam_frontend::compile_project(&entry_file, &opts)
        .with_context(|| format!("failed to check {}", entry_file.display()))?;
    Ok(project)
}

/// Compile a TS/JS project, all referenced `.erl` externs, and (optionally) the Erlang runtime.
pub fn build_project(
    entry_or_dir: &Path,
    out_dir: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    compile_rt_into: Option<&Path>,
    write_manifest_and_launcher: bool,
) -> Result<BuildOutput> {
    let entry_file = resolve_entry_file(entry_or_dir)?;
    let opts = make_frontend_options(tsconfig);

    // 1. Parse & lower entire TS/JS project graph using OXC (`sunbeam-frontend`)
    let project = sunbeam_frontend::compile_project(&entry_file, &opts)
        .with_context(|| format!("frontend compilation failed for {}", entry_file.display()))?;

    std::fs::create_dir_all(out_dir)
        .with_context(|| format!("failed to create output directory {}", out_dir.display()))?;

    // 2. Emit genuine OTP 29 `.beam` bytecode directly in Rust (`sunbeam-codegen` + `sunbeam-beam`)
    let ts_beams = sunbeam_codegen::compile_project(&project, out_dir)
        .with_context(|| format!("BEAM codegen failed for {}", entry_file.display()))?;

    // 3. Collect & compile all referenced `.erl` externs + `--extern-dir/*.erl` via `erlc`
    let mut extern_sources_set: BTreeSet<PathBuf> = BTreeSet::new();
    let mut extern_include_dirs: BTreeSet<PathBuf> = BTreeSet::new();

    for ext in &project.erl_externs {
        let p = PathBuf::from(&ext.source_path);
        if !p.is_file() {
            bail!(
                "referenced .erl extern `{}` not found at {}",
                ext.module_atom,
                p.display()
            );
        }
        if let Some(parent) = p.parent() {
            extern_include_dirs.insert(parent.to_path_buf());
        }
        extern_sources_set.insert(p);
    }

    for dir in extern_dirs {
        if !dir.is_dir() {
            bail!("--extern-dir is not a directory: {}", dir.display());
        }
        extern_include_dirs.insert(dir.clone());
        for erl in collect_erl_sources(dir, false)? {
            extern_sources_set.insert(erl);
        }
    }

    let extern_sources: Vec<PathBuf> = extern_sources_set.into_iter().collect();
    let inc_dirs: Vec<PathBuf> = extern_include_dirs.into_iter().collect();
    let extern_beams = compile_erl_files(&extern_sources, out_dir, &inc_dirs)?;

    // 4. Compile/cache Erlang runtime `.beam` files if requested
    let runtime_dir = if let Some(rt_out) = compile_rt_into {
        compile_runtime(rt_out)?;
        Some(rt_out.to_path_buf())
    } else {
        None
    };

    // 5. Write manifest JSON & executable launcher script
    if write_manifest_and_launcher {
        let manifest = BuildManifest {
            entry_file: entry_file.display().to_string(),
            entry_module: project.entry_module.clone(),
            out_dir: out_dir.display().to_string(),
            runtime_dir: runtime_dir.as_ref().map(|p| p.display().to_string()),
            modules: project
                .modules
                .iter()
                .zip(ts_beams.iter())
                .map(|(m, bp)| CompiledModuleEntry {
                    source_path: m.source_path.clone(),
                    module_atom: m.module_atom.clone(),
                    beam_file: bp.display().to_string(),
                })
                .collect(),
            erl_externs: extern_sources
                .iter()
                .zip(extern_beams.iter())
                .map(|(src, bp)| CompiledExternEntry {
                    module_atom: crate::erl::extract_erl_module_name(src),
                    source_path: src.display().to_string(),
                    beam_file: bp.display().to_string(),
                })
                .collect(),
        };
        let manifest_path = out_dir.join("sunbeam-manifest.json");
        std::fs::write(&manifest_path, serde_json::to_string_pretty(&manifest)?)?;

        let rt_pa = runtime_dir
            .as_ref()
            .map(|p| format!("-pa \"{}\" ", p.display()))
            .unwrap_or_default();
        let entry_atom = escape_erlang_atom(&project.entry_module);
        let entry_atom_bash = entry_atom.replace('\\', "\\\\").replace('$', "\\$");
        let launcher = format!(
            "#!/usr/bin/env bash\nset -euo pipefail\nDIR=\"$(cd \"$(dirname \"${{BASH_SOURCE[0]}}\")\" && pwd)\"\nCPUS=\"$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)\"\nIOT=$(( CPUS / 4 )); [ \"$IOT\" -lt 2 ] && IOT=2; [ \"$IOT\" -gt 8 ] && IOT=8\nIOP=$(( CPUS / 8 )); [ \"$IOP\" -lt 2 ] && IOP=2; [ \"$IOP\" -gt 4 ] && IOP=4\nSDIO=$(( CPUS * 2 )); [ \"$SDIO\" -lt 32 ] && SDIO=32; [ \"$SDIO\" -gt 128 ] && SDIO=128\nENV_FLAGS=()\nif [ -n \"${{SUNBEAM_ERL_FLAGS:-}}\" ]; then read -r -a ENV_FLAGS <<< \"$SUNBEAM_ERL_FLAGS\"; fi\nexec erl -noshell +P 1048576 +SDio \"$SDIO\" +IOt \"$IOT\" +IOp \"$IOP\" \"${{ENV_FLAGS[@]}}\" -pa \"$DIR\" {rt_pa}-eval \"sunbeam_rt:run_entry({entry_atom_bash})\" -extra \"{}\" \"$@\"\n",
            entry_file.display()
        );
        let launcher_path = out_dir.join("run.sh");
        std::fs::write(&launcher_path, launcher)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(
                &launcher_path,
                std::fs::Permissions::from_mode(0o755),
            );
        }
    }

    Ok(BuildOutput {
        entry_file,
        project,
        out_dir: out_dir.to_path_buf(),
        runtime_dir,
        ts_beams,
        extern_beams,
    })
}

/// Deterministic cache directory for `sunbeam run` based on canonical entry path and runtime version/location.
pub(crate) fn default_run_cache_dirs(entry_file: &Path) -> (PathBuf, PathBuf) {
    let base = crate::erl::default_cache_base();
    let rt_dir = crate::erl::default_runtime_cache_dir();

    // 32-bit FNV-1a hash of entry path for isolated per-project `.beam` dir
    let mut hash: u32 = 0x811c_9dc5;
    for b in entry_file.to_string_lossy().as_bytes() {
        hash ^= *b as u32;
        hash = hash.wrapping_mul(0x0100_0193);
    }
    let proj_dir = base.join(format!("proj_{hash:08x}"));
    (proj_dir, rt_dir)
}

/// Compile and execute a TypeScript/JavaScript entrypoint directly on Erlang/OTP 29 `erl`.
pub fn run_project(
    entry_or_dir: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    out_dir_override: Option<PathBuf>,
    erl_opts: &ErlRunOptions,
    script_args: &[String],
) -> Result<i32> {
    let entry_file = resolve_entry_file(entry_or_dir)?;
    let (build_dir, rt_dir) = match out_dir_override {
        Some(dir) => {
            let rt = dir.join("rt");
            (dir, rt)
        }
        None => default_run_cache_dirs(&entry_file),
    };

    let built = build_project(
        &entry_file,
        &build_dir,
        tsconfig,
        extern_dirs,
        Some(&rt_dir),
        false,
    )?;

    let mut code_dirs = vec![built.out_dir];
    if let Some(rt) = built.runtime_dir {
        code_dirs.push(rt);
    }

    // Prepend entry file path as plain arg 0 so `process.argv` matches Node.js:
    // `[execPath, entryFile, ...script_args]`.
    let mut full_args = Vec::with_capacity(script_args.len() + 1);
    full_args.push(built.entry_file.display().to_string());
    full_args.extend(script_args.iter().cloned());

    run_beam_entry(&built.project.entry_module, &code_dirs, &full_args, erl_opts)
}

/// Locate the nearest `package.json` walking upward from `start_dir` that defines `scripts[name]`.
fn find_package_script(start_dir: &Path, name: &str) -> Option<(PathBuf, String)> {
    let mut cur = Some(start_dir);
    while let Some(dir) = cur {
        let pkg_path = dir.join("package.json");
        if pkg_path.is_file() {
            if let Ok(raw) = std::fs::read_to_string(&pkg_path) {
                if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) {
                    if let Some(script) = val
                        .get("scripts")
                        .and_then(|s| s.get(name))
                        .and_then(|v| v.as_str())
                    {
                        return Some((dir.to_path_buf(), script.to_string()));
                    }
                }
            }
            // Stop at the nearest package.json (matching npm/bun behavior)
            break;
        }
        cur = dir.parent();
    }
    None
}

/// Shell-quote a single argument for safe forwarding to `sh -c`.
fn shell_quote(arg: &str) -> String {
    if arg.is_empty() {
        return "''".to_string();
    }
    if arg
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '/' | ':' | '=' | '@'))
    {
        return arg.to_string();
    }
    format!("'{}'", arg.replace('\'', "'\\''"))
}

/// Run a script from the nearest `package.json`'s `"scripts"` map, returning `Ok(Some(code))`
/// if found or `Ok(None)` if no matching script exists.
pub fn try_run_package_script(script_name: &str, extra_args: &[String]) -> Result<Option<i32>> {
    let cwd = std::env::current_dir().context("failed to determine current directory")?;
    let Some((pkg_dir, script_cmd)) = find_package_script(&cwd, script_name) else {
        return Ok(None);
    };

    let full_cmd = if extra_args.is_empty() {
        script_cmd.clone()
    } else {
        let quoted: Vec<String> = extra_args.iter().map(|a| shell_quote(a)).collect();
        format!("{script_cmd} {}", quoted.join(" "))
    };

    println!("$ {full_cmd}");

    // Prepend current `sunbeam` binary dir and `<pkg_dir>/node_modules/.bin` to PATH
    let mut path_entries: Vec<PathBuf> = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            path_entries.push(exe_dir.to_path_buf());
        }
    }
    let local_bin = pkg_dir.join("node_modules/.bin");
    if local_bin.is_dir() {
        path_entries.push(local_bin);
    }
    if let Some(existing) = std::env::var_os("PATH") {
        path_entries.extend(std::env::split_paths(&existing));
    }
    let joined_path = std::env::join_paths(path_entries).unwrap_or_default();

    let status = std::process::Command::new("sh")
        .arg("-c")
        .arg(&full_cmd)
        .current_dir(&pkg_dir)
        .env("PATH", joined_path)
        .stdin(std::process::Stdio::inherit())
        .stdout(std::process::Stdio::inherit())
        .stderr(std::process::Stdio::inherit())
        .status()
        .with_context(|| format!("failed to execute package.json script `{script_name}`"))?;

    Ok(Some(status.code().unwrap_or(1)))
}

/// Execute `sunbeam run <target>`: if `<target>` exists on disk, compile & run it on BEAM;
/// otherwise look up `package.json` `"scripts"` and run that script.
pub fn run_file_or_script(
    target: &str,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    out_dir_override: Option<PathBuf>,
    erl_opts: &ErlRunOptions,
    script_args: &[String],
) -> Result<i32> {
    let target_path = Path::new(target);
    if target_path.exists() {
        return run_project(
            target_path,
            tsconfig,
            extern_dirs,
            out_dir_override,
            erl_opts,
            script_args,
        );
    }

    if let Some(code) = try_run_package_script(target, script_args)? {
        return Ok(code);
    }

    bail!(
        "target `{target}` is neither an existing file/directory nor a script in package.json"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;
    use std::sync::atomic::{AtomicU64, Ordering};

    static CLI_TEST_SEQ: AtomicU64 = AtomicU64::new(0);

    fn temp_proj(prefix: &str) -> PathBuf {
        let n = CLI_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "sunbeam_cli_e2e_{prefix}_{}_{n}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn test_check_build_disasm_and_run_e2e() {
        let proj = temp_proj("multi");
        let out_dir = proj.join("dist");

        // Multi-file TS project + real .erl extern + otp:lists!
        std::fs::write(
            proj.join("helper.erl"),
            "-module(helper).\n-export([triple/1]).\ntriple(X) -> X * 3.\n",
        )
        .unwrap();

        std::fs::write(
            proj.join("math.ts"),
            "export function makeAdder(base: number): (x: number) => number {\n\
               let total = base;\n\
               return (x: number) => { total += x; return total; };\n\
             }\n",
        )
        .unwrap();

        std::fs::write(
            proj.join("index.ts"),
            "import { makeAdder } from \"./math\";\n\
             import * as helper from \"./helper.erl\";\n\
             import * as lists from \"otp:lists\";\n\
             const add = makeAdder(10);\n\
             const a = add(5);\n\
             const b = add(7);\n\
             const t = helper.triple(b);\n\
             const rev = lists.reverse([1, 2, 3]);\n\
             console.log(`RESULT:${a}:${b}:${t}:${rev.join(',')}`);\n",
        )
        .unwrap();

        // 1. sunbeam check
        let checked = check_project(&proj, None).expect("check_project");
        assert_eq!(checked.modules.len(), 2);
        assert_eq!(checked.erl_externs.len(), 1);

        // 2. sunbeam build (including runtime & .erl extern!)
        let rt_dir = out_dir.join("rt");
        let built = build_project(&proj, &out_dir, None, &[], Some(&rt_dir), true)
            .expect("build_project");
        assert_eq!(built.ts_beams.len(), 2);
        assert_eq!(built.extern_beams.len(), 1);
        assert!(out_dir.join("sunbeam-manifest.json").is_file());
        assert!(out_dir.join("run.sh").is_file());
        assert!(out_dir.join("helper.beam").is_file());

        // 3. Verify FOR1/BEAM magic & sunbeam disasm on our own compiled .beam!
        let entry_beam = out_dir.join(format!("{}.beam", built.project.entry_module));
        let raw = std::fs::read(&entry_beam).unwrap();
        assert_eq!(&raw[0..4], b"FOR1");
        assert_eq!(&raw[8..12], b"BEAM");
        let dis = crate::disasm::run_disasm(&entry_beam).expect("disasm compiled beam");
        assert!(dis.contains("'__sunbeam_init'/0"));

        // 4. Execute compiled output directly on OTP 29 via erl and verify stdout!
        let erl = crate::erl::find_otp_tool("erl").unwrap();
        let entry_atom = crate::erl::escape_erlang_atom(&built.project.entry_module);
        let run_out = Command::new(&erl)
            .arg("-noshell")
            .arg("-pa")
            .arg(&out_dir)
            .arg("-pa")
            .arg(&rt_dir)
            .arg("-eval")
            .arg(format!("sunbeam_rt:run_entry({entry_atom})"))
            .output()
            .expect("run compiled beam");
        let stdout = String::from_utf8_lossy(&run_out.stdout);
        let stderr = String::from_utf8_lossy(&run_out.stderr);
        assert!(
            run_out.status.success(),
            "erl execution failed!\nstdout: {stdout}\nstderr: {stderr}"
        );
        assert!(
            stdout.contains("RESULT:15:22:66:3,2,1"),
            "unexpected stdout: {stdout}\nstderr: {stderr}"
        );

        let _ = std::fs::remove_dir_all(&proj);
    }

    #[test]
    fn test_check_reports_syntax_error() {
        let proj = temp_proj("bad_syntax");
        let bad = proj.join("broken.ts");
        std::fs::write(&bad, "const x: number = (((;\n").unwrap();
        assert!(check_project(&bad, None).is_err());
        let _ = std::fs::remove_dir_all(&proj);
    }
}
