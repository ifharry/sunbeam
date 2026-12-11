//! Erlang/OTP (`erl` / `erlc`) discovery, incremental compilation, and execution helpers.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::SystemTime;

use anyhow::{Context, Result, bail};

/// Locate an Erlang/OTP tool (`erl` or `erlc`).
pub fn find_otp_tool(name: &str) -> Result<PathBuf> {
    for prefix in ["SUNBEAM", "SUNBEAM"] {
        let env_key = format!("{prefix}_{}", name.to_uppercase());
        if let Ok(val) = std::env::var(&env_key) {
            let p = PathBuf::from(val);
            if p.exists() {
                return Ok(p);
            }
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

    for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
        let candidate = Path::new(dir).join(name);
        if candidate.is_file() {
            return Ok(candidate);
        }
    }

    bail!(
        "could not find `{name}` in PATH, ~/.local/bin, or /opt/homebrew/bin; set SUNBEAM_{} or install Erlang/OTP",
        name.to_uppercase()
    )
}

/// Resolve a candidate path to `runtime/erl` if it contains `core/` (either directly or under `erl/`).
fn resolve_runtime_erl_candidate(candidate: &Path) -> Option<PathBuf> {
    if candidate.join("core").is_dir() {
        return Some(candidate.canonicalize().unwrap_or_else(|_| candidate.to_path_buf()));
    }
    let nested = candidate.join("erl");
    if nested.join("core").is_dir() {
        return Some(nested.canonicalize().unwrap_or(nested));
    }
    None
}

/// Locate the `runtime/erl` directory containing `core/`, `node/`, and `beam/` Erlang runtime sources.
///
/// Search priority (supports Homebrew Cellar, GitHub Release tarballs, and dev checkouts):
/// 1. `SUNBEAM_RUNTIME_DIR` or `SUNBEAM_RUNTIME_DIR` env var (accepts `.../runtime` or `.../runtime/erl`)
/// 2. Relative to `current_exe()` (checking both canonicalized symlink target and raw path):
///    - `<exe_dir>/../share/sunbeam/runtime` (Homebrew / release tarball layout)
///    - `<exe_dir>/../share/sunbeam/runtime` (legacy alias layout)
///    - `<exe_dir>/../libexec/runtime`
///    - `<exe_dir>/runtime`
///    - Ancestor `<dir>/runtime/erl` (dev Cargo target dir)
/// 3. Compile-time `CARGO_MANIFEST_DIR/../../runtime/erl` (dev checkout fallback)
/// 4. `<cwd>/runtime/erl`
pub fn find_runtime_dir() -> Result<PathBuf> {
    // 1. Explicit env override
    for env_key in ["SUNBEAM_RUNTIME_DIR", "SUNBEAM_RUNTIME_DIR"] {
        if let Ok(dir) = std::env::var(env_key) {
            let p = PathBuf::from(dir);
            if let Some(found) = resolve_runtime_erl_candidate(&p) {
                return Ok(found);
            }
        }
    }

    // 2. Installed prefix layouts relative to current_exe() (canonicalized first for Homebrew symlinks!)
    if let Ok(raw_exe) = std::env::current_exe() {
        let mut exe_dirs = Vec::new();
        if let Ok(canon_exe) = raw_exe.canonicalize() {
            if let Some(d) = canon_exe.parent() {
                exe_dirs.push(d.to_path_buf());
            }
        }
        if let Some(d) = raw_exe.parent() {
            let p = d.to_path_buf();
            if !exe_dirs.contains(&p) {
                exe_dirs.push(p);
            }
        }

        for exe_dir in &exe_dirs {
            for rel in [
                "../share/sunbeam/runtime",
                "../share/sunbeam/runtime",
                "../libexec/runtime",
                "runtime",
            ] {
                if let Some(found) = resolve_runtime_erl_candidate(&exe_dir.join(rel)) {
                    return Ok(found);
                }
            }
        }

        // Ancestor walk for dev checkouts (e.g. target/debug/sb -> ../../runtime/erl)
        for exe_dir in &exe_dirs {
            let mut cur = Some(exe_dir.as_path());
            while let Some(dir) = cur {
                if let Some(found) = resolve_runtime_erl_candidate(&dir.join("runtime")) {
                    return Ok(found);
                }
                cur = dir.parent();
            }
        }
    }

    // 3. Compile-time workspace fallback (dev checkout)
    let manifest_rt = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../runtime");
    if let Some(found) = resolve_runtime_erl_candidate(&manifest_rt) {
        return Ok(found);
    }

    // 4. CWD fallback
    if let Some(found) = resolve_runtime_erl_candidate(Path::new("runtime")) {
        return Ok(found);
    }

    bail!("could not locate `runtime/erl` directory; set SUNBEAM_RUNTIME_DIR")
}

/// Base writable cache directory for compiled runtime & project `.beam` files.
///
/// Honors `SUNBEAM_CACHE_DIR` or `SUNBEAM_CACHE_DIR` if set, otherwise defaults to
/// `<temp_dir>/sunbeam-run-cache`.
pub fn default_cache_base() -> PathBuf {
    for env_key in ["SUNBEAM_CACHE_DIR", "SUNBEAM_CACHE_DIR"] {
        if let Ok(dir) = std::env::var(env_key) {
            if !dir.trim().is_empty() {
                return PathBuf::from(dir);
            }
        }
    }
    std::env::temp_dir().join("sunbeam-run-cache")
}

/// Deterministic, version- and runtime-path-scoped writable cache directory for compiled runtime
/// `.beam` and `sunbeam_nif.so` artifacts so installed Homebrew binaries and dev checkouts never
/// collide and read-only runtime directories (`share/sunbeam/runtime`) are never written to.
pub fn default_runtime_cache_dir() -> PathBuf {
    let base = default_cache_base();
    let rt_key = find_runtime_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_default();
    let mut hash: u32 = 0x811c_9dc5;
    for b in rt_key.as_bytes() {
        hash ^= *b as u32;
        hash = hash.wrapping_mul(0x0100_0193);
    }
    base.join(format!("rt_v{}_{hash:08x}", env!("CARGO_PKG_VERSION")))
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

/// Compute tuned, core-scaled Erlang/OTP 29 VM flags based on available CPU parallelism,
/// honoring `SUNBEAM_ERL_FLAGS` and CLI `--erl-arg` overrides without conflicting defaults.
pub fn compute_erl_vm_flags(cli_extra_args: &[String]) -> Vec<String> {
    let cpus = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4);
    let io_threads = (cpus / 4).clamp(2, 8);
    let io_pollsets = (cpus / 8).clamp(2, 4).min(io_threads);
    let dirty_io = (cpus * 2).clamp(32, 128);

    let env_flags: Vec<String> = std::env::var("SUNBEAM_ERL_FLAGS")
        .ok()
        .map(|s| s.split_whitespace().map(String::from).collect())
        .unwrap_or_default();

    let has_override = |flag: &str| {
        env_flags.iter().any(|a| a == flag) || cli_extra_args.iter().any(|a| a == flag)
    };

    let mut flags = Vec::with_capacity(12 + env_flags.len() + cli_extra_args.len());
    if !has_override("+P") {
        flags.push("+P".to_string());
        flags.push("1048576".to_string());
    }
    if !has_override("+SDio") {
        flags.push("+SDio".to_string());
        flags.push(dirty_io.to_string());
    }
    if !has_override("+IOt") && !has_override("+IOp") {
        flags.push("+IOt".to_string());
        flags.push(io_threads.to_string());
        flags.push("+IOp".to_string());
        flags.push(io_pollsets.to_string());
    }
    flags.extend(env_flags);
    flags.extend(cli_extra_args.iter().cloned());
    flags
}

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

/// Incrementally ensure `sunbeam_nif.so` is available inside `out_rt_dir` without EVER writing
/// into `runtime/nif/` (which may be read-only in Homebrew Cellar or release installations).
fn ensure_nif_built(rt_erl_dir: &Path, out_rt_dir: &Path) -> Result<Option<PathBuf>> {
    let Some(nif_dir) = rt_erl_dir.parent().map(|p| p.join("nif")) else {
        return Ok(None);
    };
    if !nif_dir.is_dir() {
        return Ok(None);
    }

    std::fs::create_dir_all(out_rt_dir)?;
    let out_so = out_rt_dir.join("sunbeam_nif.so");
    let src_so = nif_dir.join("sunbeam_nif.so");
    let build_script = nif_dir.join("build_nif.sh");
    let newest_src = newest_file_mtime(&nif_dir, &["c", "h", "rs"], &["build_nif.sh", "Cargo.toml"]);

    let out_so_mtime = std::fs::metadata(&out_so).and_then(|m| m.modified()).ok();
    let src_so_mtime = std::fs::metadata(&src_so).and_then(|m| m.modified()).ok();

    let out_up_to_date = match out_so_mtime {
        Some(ot) => {
            newest_src.is_none_or(|st| ot >= st) && src_so_mtime.is_none_or(|bt| ot >= bt)
        }
        None => false,
    };

    if out_up_to_date {
        return Ok(Some(nif_dir));
    }

    // 1. If a pre-built `sunbeam_nif.so` sits alongside the installed runtime and is up to date,
    //    copy it straight into the writable `out_rt_dir` (no C compiler needed!).
    let src_so_fresh = match (newest_src, src_so_mtime) {
        (Some(st), Some(bt)) => bt >= st,
        (None, Some(_)) => true,
        _ => false,
    };
    if src_so_fresh && src_so.is_file() {
        std::fs::copy(&src_so, &out_so).with_context(|| {
            format!(
                "failed to copy NIF {} -> {}",
                src_so.display(),
                out_so.display()
            )
        })?;
        return Ok(Some(nif_dir));
    }

    // 2. Otherwise build directly into the writable `out_rt_dir` (NEVER into read-only `nif_dir`).
    if build_script.is_file() {
        let mut cmd = Command::new("bash");
        cmd.arg(&build_script).arg(out_rt_dir);
        if let Ok(erl) = find_otp_tool("erl") {
            cmd.env("ERL", erl);
        }
        if let Ok(erlc) = find_otp_tool("erlc") {
            cmd.env("ERLC", erlc);
        }
        if let Ok(output) = cmd.output() {
            if !output.status.success() && std::env::var_os("SUNBEAM_DEBUG_NIF").is_some() {
                let stderr = String::from_utf8_lossy(&output.stderr);
                eprintln!(
                    "note: optional native NIF build skipped ({}); using pure Erlang runtime\n{}",
                    output.status, stderr
                );
            }
        }
    }

    Ok(Some(nif_dir))
}

/// Compile the `sunbeam` Erlang runtime (`runtime/erl/core`, `runtime/erl/node`,
/// `runtime/erl/beam`, and optional `runtime/nif`) into `out_rt_dir`.
///
/// Acquires an exclusive advisory file lock on `<out_rt_dir>.lock` so concurrent `sunbeam run`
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

    // Auto-build native NIF (`runtime/nif/sunbeam_nif.so` + `sunbeam_nif.erl`) if present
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

/// Erlang VM / distributed Erlang (`disterl`) options for `sunbeam run`.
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

/// Build the `erl` `Command` to execute a compiled `sunbeam` entrypoint module on Erlang/OTP 29.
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
    cmd.args(compute_erl_vm_flags(&erl_opts.erl_args));

    if let Some(sname) = &erl_opts.sname {
        cmd.arg("-sname").arg(sname);
    }
    if let Some(name) = &erl_opts.name {
        cmd.arg("-name").arg(name);
    }
    if let Some(cookie) = &erl_opts.cookie {
        cmd.arg("-setcookie").arg(cookie);
    }

    for dir in code_dirs {
        cmd.arg("-pa").arg(dir);
    }

    let atom = escape_erlang_atom(entry_module);
    cmd.arg("-eval").arg(format!("sunbeam_rt:run_entry({atom})"));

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

/// Spawn a compiled `sunbeam` entrypoint module on Erlang/OTP 29 `erl` as a child process.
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

/// Execute a compiled `sunbeam` entrypoint module on Erlang/OTP 29 `erl`.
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
            escape_erlang_atom("sunbeam$mod$a_b_12345678"),
            "'sunbeam$mod$a_b_12345678'"
        );
        assert_eq!(escape_erlang_atom("a'b\\c"), "'a\\'b\\\\c'");
    }

    #[test]
    fn test_compute_erl_vm_flags_scales_and_respects_overrides() {
        let flags = compute_erl_vm_flags(&[]);
        let pos_iot = flags.iter().position(|f| f == "+IOt").expect("+IOt missing");
        let pos_iop = flags.iter().position(|f| f == "+IOp").expect("+IOp missing");
        let iot: usize = flags[pos_iot + 1].parse().unwrap();
        let iop: usize = flags[pos_iop + 1].parse().unwrap();
        assert!((2..=8).contains(&iot));
        assert!((2..=4).contains(&iop));
        assert!(iop <= iot);

        // User override of +IOt suppresses default +IOt/+IOp so OTP never sees +IOp > +IOt
        let overridden = compute_erl_vm_flags(&["+IOt".into(), "1".into()]);
        assert_eq!(overridden.iter().filter(|f| *f == "+IOt").count(), 1);
        assert!(!overridden.iter().any(|f| f == "+IOp"));
    }
}
