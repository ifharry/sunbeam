//! `sb watch <entry>` & `sb dev <entry>` — watch project files with automatic zero-downtime
//! BEAM hot code reloading (default for `sb watch`) or full process restart (`--restart`).

use std::collections::BTreeMap;
use std::io::{IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::process::Child;
use std::time::{Duration, Instant, SystemTime};

use anyhow::Result;

use crate::build::{BuildOutput, build_project, resolve_entry_file};
use crate::erl::{
    ErlRunOptions, default_cache_base, default_runtime_cache_dir, ensure_epmd_running,
    spawn_beam_entry,
};
use crate::reload::push_beam_files_to_node;

const WATCH_EXTENSIONS: &[&str] = &[
    "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "erl", "hrl", "json",
];

const IGNORED_DIRS: &[&str] = &[
    "node_modules",
    ".git",
    "target",
    "dist",
    "dist-beam",
    ".sunbeam",
    ".sunbeam",
];

fn use_color() -> bool {
    std::env::var_os("NO_COLOR").is_none() && std::io::stdout().is_terminal()
}

fn watch_tag(label: &str) -> String {
    if use_color() {
        format!("\x1b[36m[{label}]\x1b[0m")
    } else {
        format!("[{label}]")
    }
}

fn c_green(s: &str) -> String {
    if use_color() {
        format!("\x1b[32m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

fn c_yellow(s: &str) -> String {
    if use_color() {
        format!("\x1b[33m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

/// RAII guard ensuring the spawned BEAM child process is cleanly terminated on exit.
struct ChildGuard {
    child: Option<Child>,
    cleanup_dir: Option<PathBuf>,
}

impl ChildGuard {
    fn new(child: Option<Child>, cleanup_dir: Option<PathBuf>) -> Self {
        Self { child, cleanup_dir }
    }

    fn stop(&mut self) {
        if let Some(mut c) = self.child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        self.stop();
        if let Some(dir) = self.cleanup_dir.take() {
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}

/// Scan `root` recursively for watched source files and record `(mtime, len)`.
fn snapshot_watch_tree(root: &Path) -> BTreeMap<PathBuf, (SystemTime, u64)> {
    let mut snap = BTreeMap::new();
    collect_watch_files(root, &mut snap);
    snap
}

fn collect_watch_files(dir: &Path, out: &mut BTreeMap<PathBuf, (SystemTime, u64)>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if path.is_dir() {
            if IGNORED_DIRS.contains(&name) || name.starts_with('.') {
                continue;
            }
            collect_watch_files(&path, out);
        } else if path.is_file() {
            let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");
            if WATCH_EXTENSIONS.contains(&ext) {
                if let Ok(meta) = path.metadata() {
                    if let Ok(mtime) = meta.modified() {
                        out.insert(path, (mtime, meta.len()));
                    }
                }
            }
        }
    }
}

/// Return the first changed/added/removed path between two snapshots, if any.
fn first_change(
    prev: &BTreeMap<PathBuf, (SystemTime, u64)>,
    next: &BTreeMap<PathBuf, (SystemTime, u64)>,
) -> Option<PathBuf> {
    for (p, meta) in next {
        match prev.get(p) {
            Some(old) if old == meta => {}
            _ => return Some(p.clone()),
        }
    }
    for p in prev.keys() {
        if !next.contains_key(p) {
            return Some(p.clone());
        }
    }
    None
}

/// Find the best project root directory to watch for `entry_file`.
fn infer_watch_root(entry_file: &Path) -> PathBuf {
    let start = entry_file.parent().unwrap_or_else(|| Path::new("."));
    let mut cur = Some(start);
    while let Some(dir) = cur {
        if dir.join("package.json").is_file() || dir.join("tsconfig.json").is_file() {
            return dir.to_path_buf();
        }
        cur = dir.parent();
    }
    start.to_path_buf()
}

/// 64-bit FNV-1a hash + length of a `.beam` file for fast exact change detection.
fn hash_file_bytes(path: &Path) -> Option<(u64, usize)> {
    let bytes = std::fs::read(path).ok()?;
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in &bytes {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    Some((hash, bytes.len()))
}

fn collect_beam_hashes(built: &BuildOutput) -> BTreeMap<PathBuf, (u64, usize)> {
    let mut map = BTreeMap::new();
    for p in built.ts_beams.iter().chain(built.extern_beams.iter()) {
        if let Some(h) = hash_file_bytes(p) {
            map.insert(p.clone(), h);
        }
    }
    map
}

fn spawn_from_built(
    built: &BuildOutput,
    erl_opts: &ErlRunOptions,
    script_args: &[String],
) -> Result<Child> {
    let mut code_dirs = vec![built.out_dir.clone()];
    if let Some(rt) = &built.runtime_dir {
        code_dirs.push(rt.clone());
    }

    let mut full_args = Vec::with_capacity(script_args.len() + 1);
    full_args.push(built.entry_file.display().to_string());
    full_args.extend(script_args.iter().cloned());

    spawn_beam_entry(&built.project.entry_module, &code_dirs, &full_args, erl_opts)
}

/// Run `sb watch <entry>` (live zero-downtime hot reload by default, or full restart with `--restart`).
pub fn run_watch(
    entry_or_dir: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    erl_opts: &ErlRunOptions,
    script_args: &[String],
    restart_mode: bool,
    label: &str,
) -> Result<i32> {
    let entry_file = resolve_entry_file(entry_or_dir)?;
    let watch_root = infer_watch_root(&entry_file);
    let tag = watch_tag(label);

    let build_dir = default_cache_base().join(format!("watch_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&build_dir);
    std::fs::create_dir_all(&build_dir)?;
    let rt_dir = default_runtime_cache_dir();

    // Configure distributed Erlang node + cookie automatically in live hot-reload mode.
    let mut effective_erl_opts = erl_opts.clone();
    let target_node_and_cookie: Option<(String, String)> = if !restart_mode {
        ensure_epmd_running();
        let target_node = if let Some(ref name) = effective_erl_opts.name {
            name.clone()
        } else if let Some(ref sname) = effective_erl_opts.sname {
            sname.clone()
        } else {
            let sname = format!("sb_watch_{}", std::process::id());
            effective_erl_opts.sname = Some(sname.clone());
            sname
        };
        let cookie = if let Some(ref c) = effective_erl_opts.cookie {
            c.clone()
        } else {
            let c = format!("sb_watch_cookie_{}", std::process::id());
            effective_erl_opts.cookie = Some(c.clone());
            c
        };
        Some((target_node, cookie))
    } else {
        None
    };

    if let Some((ref node, _)) = target_node_and_cookie {
        println!(
            "{tag} live hot-reload on node {node} (watching {}, Ctrl-C to stop)",
            watch_root.display()
        );
    } else {
        println!(
            "{tag} watching {} in restart mode (Ctrl-C to stop)",
            watch_root.display()
        );
    }
    let _ = std::io::stdout().flush();

    let mut snap = snapshot_watch_tree(&watch_root);
    let mut beam_hashes: BTreeMap<PathBuf, (u64, usize)> = BTreeMap::new();
    let mut guard = ChildGuard::new(None, Some(build_dir.clone()));

    let t0 = Instant::now();
    match build_project(
        &entry_file,
        &build_dir,
        tsconfig.clone(),
        extern_dirs,
        Some(&rt_dir),
        false,
    ) {
        Ok(built) => {
            beam_hashes = collect_beam_hashes(&built);
            let ms = t0.elapsed().as_millis();
            println!(
                "{tag} compiled {} module(s) in {ms}ms — running {}",
                built.ts_beams.len(),
                entry_file.display()
            );
            let _ = std::io::stdout().flush();
            match spawn_from_built(&built, &effective_erl_opts, script_args) {
                Ok(c) => guard.child = Some(c),
                Err(err) => eprintln!("{tag} failed to start BEAM node: {err:#}"),
            }
        }
        Err(err) => {
            eprintln!("{tag} initial build error: {err:#}");
        }
    }

    let poll_interval = Duration::from_millis(100);
    let debounce_interval = Duration::from_millis(100);

    loop {
        std::thread::sleep(poll_interval);

        // Reap child if it exited on its own so we report exit status cleanly.
        if let Some(c) = guard.child.as_mut() {
            if let Ok(Some(status)) = c.try_wait() {
                let code = status.code().unwrap_or(1);
                if code == 0 {
                    println!("{tag} process exited cleanly (waiting for changes...)");
                } else {
                    eprintln!("{tag} process exited with code {code} (waiting for changes...)");
                }
                let _ = std::io::stdout().flush();
                guard.child = None;
            }
        }

        let next_snap = snapshot_watch_tree(&watch_root);
        let Some(changed) = first_change(&snap, &next_snap) else {
            continue;
        };

        // ~100ms debounce so multi-file saves or editor write+rename settle into one reload.
        std::thread::sleep(debounce_interval);
        snap = snapshot_watch_tree(&watch_root);

        let rel = changed
            .strip_prefix(&watch_root)
            .unwrap_or(&changed)
            .display();
        let change_start = Instant::now();

        if restart_mode || guard.child.is_none() {
            println!("{tag} changed: {rel} — restarting...");
            let _ = std::io::stdout().flush();
            guard.stop();
            match build_project(
                &entry_file,
                &build_dir,
                tsconfig.clone(),
                extern_dirs,
                Some(&rt_dir),
                false,
            ) {
                Ok(built) => {
                    beam_hashes = collect_beam_hashes(&built);
                    let ms = change_start.elapsed().as_millis();
                    println!(
                        "{tag} compiled {} module(s) in {ms}ms — running {}",
                        built.ts_beams.len(),
                        entry_file.display()
                    );
                    let _ = std::io::stdout().flush();
                    match spawn_from_built(&built, &effective_erl_opts, script_args) {
                        Ok(c) => guard.child = Some(c),
                        Err(err) => eprintln!("{tag} failed to start BEAM node: {err:#}"),
                    }
                }
                Err(err) => {
                    eprintln!("{tag} compile error: {err:#}");
                }
            }
            continue;
        }

        // Live zero-downtime hot reload!
        let built = match build_project(
            &entry_file,
            &build_dir,
            tsconfig.clone(),
            extern_dirs,
            Some(&rt_dir),
            false,
        ) {
            Ok(b) => b,
            Err(err) => {
                // Keep the running BEAM node 100% alive while the user fixes the typo!
                eprintln!(
                    "{tag} {} (running node untouched): {err:#}",
                    c_yellow("compile error")
                );
                continue;
            }
        };

        let next_hashes = collect_beam_hashes(&built);
        let changed_beams: Vec<PathBuf> = next_hashes
            .iter()
            .filter_map(|(path, h)| match beam_hashes.get(path) {
                Some(old) if old == h => None,
                _ => Some(path.clone()),
            })
            .collect();
        beam_hashes = next_hashes;

        if changed_beams.is_empty() {
            println!("{tag} changed: {rel} — no bytecode changes");
            let _ = std::io::stdout().flush();
            continue;
        }

        if let Some((ref target_node, ref cookie)) = target_node_and_cookie {
            match push_beam_files_to_node(target_node, Some(cookie), &changed_beams, change_start) {
                Ok(summary) => {
                    println!(
                        "{tag} {} {} module(s) ({} live GenServer(s) upgraded) in {}ms",
                        c_green("hot-reloaded"),
                        summary.upgraded_modules.len(),
                        summary.upgraded_servers,
                        summary.elapsed_ms
                    );
                    let _ = std::io::stdout().flush();
                }
                Err(err) => {
                    // Check if the child exited while we were compiling; if so, restart cleanly.
                    let exited = guard
                        .child
                        .as_mut()
                        .and_then(|c| c.try_wait().ok())
                        .flatten()
                        .is_some();
                    if exited {
                        guard.child = None;
                        println!("{tag} process exited — restarting with updated code...");
                        let _ = std::io::stdout().flush();
                        match spawn_from_built(&built, &effective_erl_opts, script_args) {
                            Ok(c) => guard.child = Some(c),
                            Err(e) => eprintln!("{tag} restart failed: {e:#}"),
                        }
                    } else {
                        eprintln!("{tag} hot reload failed (node still running): {err:#}");
                    }
                }
            }
        }
    }
}

/// Run `sb dev <entry>`: watch mode (restarts cleanly on save, or hot-reloads with `--hot`).
pub fn run_dev(
    entry_or_dir: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    erl_opts: &ErlRunOptions,
    script_args: &[String],
    restart_mode: bool,
) -> Result<i32> {
    run_watch(
        entry_or_dir,
        tsconfig,
        extern_dirs,
        erl_opts,
        script_args,
        restart_mode,
        "sb dev",
    )
}
