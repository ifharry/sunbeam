//! Erlang/OTP (`erl` / `erlc`) discovery, incremental compilation, and execution helpers.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::SystemTime;

use anyhow::{Context, Result, bail};

/// Locate an Erlang/OTP tool (`erl` or `erlc`).
pub fn find_otp_tool(name: &str) -> Result<PathBuf> {
    let env_key = format!("TSBEAM_{}", name.to_uppercase());
    if let Ok(val) = std::env::var(&env_key) {
        let p = PathBuf::from(val);
        if p.exists() {
            return Ok(p);
        }
    }

    // Check PATH first
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join(name);
            if candidate.is_file() {
                return Ok(candidate);
            }
        }
    }

    // Common fallback locations (including ~/.local/bin)
    if let Ok(home) = std::env::var("HOME") {
        let local_bin = PathBuf::from(home).join(".local/bin").join(name);
        if local_bin.is_file() {
            return Ok(local_bin);
        }
    }

    for dir in ["/usr/local/bin", "/usr/bin"] {
        let candidate = Path::new(dir).join(name);
        if candidate.is_file() {
            return Ok(candidate);
        }
    }

    bail!("could not find `{name}` in PATH or ~/.local/bin; set {env_key} or install Erlang/OTP 29")
}

/// Locate the `runtime/erl` directory containing `core/` and `node/` Erlang runtime sources.
pub fn find_runtime_dir() -> Result<PathBuf> {
    if let Ok(dir) = std::env::var("TSBEAM_RUNTIME_DIR") {
        let p = PathBuf::from(dir);
        if p.join("core").is_dir() {
            return Ok(p);
        }
    }

    // Walk up from current executable path (works for target/debug/tsbeam, installed bins, etc.)
    if let Ok(exe) = std::env::current_exe() {
        let mut cur = exe.parent();
        while let Some(dir) = cur {
            let candidate = dir.join("runtime/erl");
            if candidate.join("core").is_dir() {
                return Ok(candidate);
            }
            cur = dir.parent();
        }
    }

    // Compile-time workspace fallback
    let manifest_rt = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../runtime/erl");
    if manifest_rt.join("core").is_dir() {
        return Ok(manifest_rt.canonicalize().unwrap_or(manifest_rt));
    }

    // CWD fallback
    let cwd_rt = PathBuf::from("runtime/erl");
    if cwd_rt.join("core").is_dir() {
        return Ok(cwd_rt.canonicalize().unwrap_or(cwd_rt));
    }

    bail!("could not locate `runtime/erl` directory; set TSBEAM_RUNTIME_DIR")
}

/// Collect all non-test `.erl` source files in a directory (non-recursive).
pub fn collect_erl_sources(dir: &Path, include_tests: bool) -> Result<Vec<PathBuf>> {
    let mut files = Vec::new();
    if !dir.is_dir() {
        return Ok(files);
    }
    for entry in std::fs::read_dir(dir)
        .with_context(|| format!("failed to read directory {}", dir.display()))?
    {
        let entry = entry?;
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) == Some("erl") {
            let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("");
            if !include_tests && stem.ends_with("_tests") {
                continue;
            }
            files.push(path);
        }
    }
    files.sort();
    Ok(files)
}

/// Return the newest modification time of any `.hrl` file in the given include directories.
fn newest_header_mtime(include_dirs: &[PathBuf]) -> Option<SystemTime> {
    let mut newest: Option<SystemTime> = None;
    for dir in include_dirs {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) == Some("hrl") {
                if let Ok(meta) = path.metadata() {
                    if let Ok(mtime) = meta.modified() {
                        newest = Some(match newest {
                            Some(cur) if cur >= mtime => cur,
                            _ => mtime,
                        });
                    }
                }
            }
        }
    }
    newest
}

/// Extract `-module(Name).` from an `.erl` file, falling back to its filename stem.
pub fn extract_erl_module_name(erl_path: &Path) -> String {
    if let Ok(src) = std::fs::read_to_string(erl_path) {
        for line in src.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("-module(") {
                if let Some(end) = rest.find(')') {
                    let atom = rest[..end].trim().trim_matches('\'');
                    if !atom.is_empty() {
                        return atom.to_string();
                    }
                }
            }
        }
    }
    erl_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("extern")
        .to_string()
}

/// Incrementally compile `.erl` files into `out_dir` using `erlc`.
///
/// Only files whose target `.beam` is missing or older than the `.erl` file (or `.hrl` headers)
/// are recompiled. Returns the `.beam` paths for all inputs.
pub fn compile_erl_files(
    erl_files: &[PathBuf],
    out_dir: &Path,
    include_dirs: &[PathBuf],
) -> Result<Vec<PathBuf>> {
    std::fs::create_dir_all(out_dir)
        .with_context(|| format!("failed to create output dir {}", out_dir.display()))?;

    if erl_files.is_empty() {
        return Ok(Vec::new());
    }

    let hdr_mtime = newest_header_mtime(include_dirs);
    let mut stale = Vec::new();
    let mut outputs = Vec::with_capacity(erl_files.len());

    for erl_file in erl_files {
        let mod_name = extract_erl_module_name(erl_file);
        let beam_path = out_dir.join(format!("{mod_name}.beam"));

        let needs_compile = match (
            std::fs::metadata(erl_file).and_then(|m| m.modified()),
            std::fs::metadata(&beam_path).and_then(|m| m.modified()),
        ) {
            (Ok(src_t), Ok(beam_t)) => {
                src_t > beam_t || hdr_mtime.is_some_and(|ht| ht > beam_t)
            }
            _ => true,
        };

        if needs_compile {
            stale.push(erl_file.clone());
        }
        outputs.push(beam_path);
    }

    if !stale.is_empty() {
        let erlc = find_otp_tool("erlc")?;
        let mut cmd = Command::new(&erlc);
        cmd.arg("-o").arg(out_dir);
        for inc in include_dirs {
            cmd.arg("-I").arg(inc);
        }
        for file in &stale {
            cmd.arg(file);
        }
        let output = cmd
            .output()
            .with_context(|| format!("failed to invoke {}", erlc.display()))?;
        if !output.status.success() {
            let stdout = String::from_utf8_lossy(&output.stdout);
            let stderr = String::from_utf8_lossy(&output.stderr);
            bail!(
                "erlc failed (status {}) compiling {} file(s):\n{}{}",
                output.status,
                stale.len(),
                stdout,
                stderr
            );
        }
    }

    Ok(outputs)
}

/// Standard high-throughput 16-core OTP 29 BEAM VM flags.
pub const DEFAULT_ERL_VM_FLAGS: &[&str] = &["+P", "1048576", "+SDio", "32"];

/// Return the newest modification time of any file matching `exts` (or exact filenames) in `dir`.
fn newest_file_mtime(dir: &Path, exts: &[&str], exact_names: &[&str]) -> Option<SystemTime> {
    let mut newest: Option<SystemTime> = None;
    let Ok(entries) = std::fs::read_dir(dir) else {
        return None;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let name = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
        let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");
        if exact_names.contains(&name) || exts.contains(&ext) {
            if let Ok(mtime) = path.metadata().and_then(|m| m.modified()) {
                newest = Some(match newest {
                    Some(cur) if cur >= mtime => cur,
                    _ => mtime,
                });
            }
        }
    }
    newest
}

/// Incrementally build `runtime/nif/tsbeam_nif.so` (if `runtime/nif/` exists) and copy it into `out_rt_dir`.
fn ensure_nif_built(rt_erl_dir: &Path, out_rt_dir: &Path) -> Result<Option<PathBuf>> {
    let Some(nif_dir) = rt_erl_dir.parent().map(|p| p.join("nif")) else {
        return Ok(None);
    };
    if !nif_dir.is_dir() {
        return Ok(None);
    }

    std::fs::create_dir_all(out_rt_dir)?;
    let out_so = out_rt_dir.join("tsbeam_nif.so");
    let src_so = nif_dir.join("tsbeam_nif.so");
    let build_script = nif_dir.join("build_nif.sh");
    let newest_src = newest_file_mtime(&nif_dir, &["c", "h", "rs"], &["build_nif.sh", "Cargo.toml"]);

    let src_so_stale = match (
        newest_src,
        std::fs::metadata(&src_so).and_then(|m| m.modified()).ok(),
    ) {
        (Some(st), Some(bt)) => st > bt,
        (_, None) => true,
        (None, Some(_)) => false,
    };

    if src_so_stale && build_script.is_file() {
        let output = Command::new("bash")
            .arg(&build_script)
            .current_dir(&nif_dir)
            .output()
            .with_context(|| format!("failed to run {}", build_script.display()))?;
        if !output.status.success() {
            let stdout = String::from_utf8_lossy(&output.stdout);
            let stderr = String::from_utf8_lossy(&output.stderr);
            bail!(
                "NIF build failed ({}):\n{}{}",
                output.status,
                stdout,
                stderr
            );
        }
    }

    if src_so.is_file() {
        let needs_copy = match (
            std::fs::metadata(&src_so).and_then(|m| m.modified()).ok(),
            std::fs::metadata(&out_so).and_then(|m| m.modified()).ok(),
        ) {
            (Some(st), Some(ot)) => st > ot,
            (Some(_), None) => true,
            _ => false,
        };
        if needs_copy {
            std::fs::copy(&src_so, &out_so).with_context(|| {
                format!(
                    "failed to copy NIF {} -> {}",
                    src_so.display(),
                    out_so.display()
                )
            })?;
        }
    }

    Ok(Some(nif_dir))
}

/// Compile the `tsbeam` Erlang runtime (`runtime/erl/core`, `runtime/erl/node`,
/// `runtime/erl/beam`, and optional `runtime/nif`) into `out_rt_dir`.
///
/// Acquires an exclusive advisory file lock on `<out_rt_dir>.lock` so concurrent `tsbeam run`
/// invocations (e.g., two distributed Erlang nodes booting simultaneously) never race on `erlc`.
pub fn compile_runtime(out_rt_dir: &Path) -> Result<Vec<PathBuf>> {
    if let Some(parent) = out_rt_dir.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    let lock_path = out_rt_dir.with_extension("lock");
    let lock_file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .with_context(|| format!("failed to open runtime lock {}", lock_path.display()))?;
    lock_file
        .lock()
        .with_context(|| format!("failed to lock {}", lock_path.display()))?;

    let rt_dir = find_runtime_dir()?;
    let core_dir = rt_dir.join("core");
    let node_dir = rt_dir.join("node");
    let beam_dir = rt_dir.join("beam");

    let mut sources = collect_erl_sources(&core_dir, false)?;
    sources.extend(collect_erl_sources(&node_dir, false)?);
    let mut include_dirs = vec![rt_dir.clone(), core_dir, node_dir];

    if beam_dir.is_dir() {
        sources.extend(collect_erl_sources(&beam_dir, false)?);
        include_dirs.push(beam_dir);
    }

    // Auto-build native NIF (`runtime/nif/tsbeam_nif.so` + `tsbeam_nif.erl`) if present
    let nif_res = ensure_nif_built(&rt_dir, out_rt_dir);
    let result = match nif_res {
        Ok(Some(nif_dir)) => {
            sources.extend(collect_erl_sources(&nif_dir, false)?);
            include_dirs.push(nif_dir);
            compile_erl_files(&sources, out_rt_dir, &include_dirs)
        }
        Ok(None) => compile_erl_files(&sources, out_rt_dir, &include_dirs),
        Err(e) => Err(e),
    };

    // Prune any stale `.beam` files left over from removed/renamed runtime modules
    if let Ok(ref expected_beams) = result {
        let expected_names: std::collections::HashSet<_> = expected_beams
            .iter()
            .filter_map(|p| p.file_name().map(|n| n.to_os_string()))
            .collect();
        if let Ok(entries) = std::fs::read_dir(out_rt_dir) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.extension().and_then(|e| e.to_str()) == Some("beam") {
                    if let Some(name) = p.file_name() {
                        if !expected_names.contains(name) {
                            let _ = std::fs::remove_file(&p);
                        }
                    }
                }
            }
        }
    }

    let _ = lock_file.unlock();
    result
}

/// Ensure `epmd` (Erlang Port Mapper Daemon) is running in the background when distributed
/// Erlang (`-sname` / `-name`) is used. Silently ignores failures if `epmd` is already running.
pub fn ensure_epmd_running() {
    if let Ok(epmd) = find_otp_tool("epmd") {
        let _ = Command::new(epmd)
            .arg("-daemon")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

/// Return `true` if `target_node` uses Erlang long-name syntax (host part after `@` contains `.`).
pub fn is_long_node_name(target_node: &str) -> bool {
    target_node
        .split_once('@')
        .is_some_and(|(_, host)| host.contains('.'))
}

/// Escape an Erlang atom for single-quoted literal syntax `'...'`.
pub fn escape_erlang_atom(atom: &str) -> String {
    let mut out = String::with_capacity(atom.len() + 2);
    out.push('\'');
    for ch in atom.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '\'' => out.push_str("\\'"),
            _ => out.push(ch),
        }
    }
    out.push('\'');
    out
}

/// Erlang VM / distributed Erlang (`disterl`) options for `tsbeam run`.
#[derive(Debug, Clone, Default)]
pub struct ErlRunOptions {
    /// Short distributed node name (`-sname <sname>`).
    pub sname: Option<String>,
    /// Long distributed node name (`-name <name>`).
    pub name: Option<String>,
    /// Erlang distribution magic cookie (`-setcookie <cookie>`).
    pub cookie: Option<String>,
    /// Additional raw arguments passed directly to `erl`.
    pub erl_args: Vec<String>,
}

/// Build the `erl` `Command` to execute a compiled `tsbeam` entrypoint module on Erlang/OTP 29.
pub fn build_beam_entry_command(
    entry_module: &str,
    code_dirs: &[PathBuf],
    script_args: &[String],
    erl_opts: &ErlRunOptions,
) -> Result<(PathBuf, Command)> {
    if erl_opts.sname.is_some() || erl_opts.name.is_some() {
        ensure_epmd_running();
    }
    let erl = find_otp_tool("erl")?;
    let mut cmd = Command::new(&erl);
    cmd.arg("-noshell");
    cmd.args(DEFAULT_ERL_VM_FLAGS);

    if let Some(sname) = &erl_opts.sname {
        cmd.arg("-sname").arg(sname);
    }
    if let Some(name) = &erl_opts.name {
        cmd.arg("-name").arg(name);
    }
    if let Some(cookie) = &erl_opts.cookie {
        cmd.arg("-setcookie").arg(cookie);
    }
    for extra in &erl_opts.erl_args {
        cmd.arg(extra);
    }

    for dir in code_dirs {
        cmd.arg("-pa").arg(dir);
    }

    let atom = escape_erlang_atom(entry_module);
    cmd.arg("-eval").arg(format!("tsbeam_rt:run_entry({atom})"));

    if !script_args.is_empty() {
        cmd.arg("-extra");
        for arg in script_args {
            cmd.arg(arg);
        }
    }

    cmd.stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    Ok((erl, cmd))
}

/// Spawn a compiled `tsbeam` entrypoint module on Erlang/OTP 29 `erl` as a child process.
pub fn spawn_beam_entry(
    entry_module: &str,
    code_dirs: &[PathBuf],
    script_args: &[String],
    erl_opts: &ErlRunOptions,
) -> Result<std::process::Child> {
    let (erl, mut cmd) = build_beam_entry_command(entry_module, code_dirs, script_args, erl_opts)?;
    cmd.spawn()
        .with_context(|| format!("failed to spawn {}", erl.display()))
}

/// Execute a compiled `tsbeam` entrypoint module on Erlang/OTP 29 `erl`.
///
/// Inherits stdin/stdout/stderr and returns the exact process exit code.
pub fn run_beam_entry(
    entry_module: &str,
    code_dirs: &[PathBuf],
    script_args: &[String],
    erl_opts: &ErlRunOptions,
) -> Result<i32> {
    let (erl, mut cmd) = build_beam_entry_command(entry_module, code_dirs, script_args, erl_opts)?;

    let status = cmd
        .status()
        .with_context(|| format!("failed to run {}", erl.display()))?;

    Ok(status.code().unwrap_or(1))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_find_erl_and_erlc() {
        assert!(find_otp_tool("erl").is_ok());
        assert!(find_otp_tool("erlc").is_ok());
    }

    #[test]
    fn test_escape_erlang_atom() {
        assert_eq!(escape_erlang_atom("lists"), "'lists'");
        assert_eq!(
            escape_erlang_atom("tsbeam$mod$a_b_12345678"),
            "'tsbeam$mod$a_b_12345678'"
        );
        assert_eq!(escape_erlang_atom("a'b\\c"), "'a\\'b\\\\c'");
    }
}
