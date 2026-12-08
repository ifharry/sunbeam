//! `tsbeam dev <entry>` — watch mode that rebuilds and restarts cleanly on file save.

use std::collections::BTreeMap;
use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::process::Child;
use std::time::{Duration, Instant, SystemTime};

use anyhow::Result;

use crate::build::{build_project, default_run_cache_dirs, resolve_entry_file};
use crate::erl::{ErlRunOptions, spawn_beam_entry};

const WATCH_EXTENSIONS: &[&str] = &[
    "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "erl", "hrl", "json",
];

const IGNORED_DIRS: &[&str] = &[
    "node_modules",
    ".git",
    "target",
    "dist",
    "dist-beam",
    ".tsbeam",
];

fn use_color() -> bool {
    std::env::var_os("NO_COLOR").is_none() && std::io::stdout().is_terminal()
}

fn tag() -> String {
    if use_color() {
        "\x1b[36m[tsbeam dev]\x1b[0m".to_string()
    } else {
        "[tsbeam dev]".to_string()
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

fn stop_child(child: &mut Option<Child>) {
    if let Some(mut c) = child.take() {
        let _ = c.kill();
        let _ = c.wait();
    }
}

fn build_and_spawn(
    entry_file: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    erl_opts: &ErlRunOptions,
    script_args: &[String],
) -> Result<Child> {
    let start = Instant::now();
    let (build_dir, rt_dir) = default_run_cache_dirs(entry_file);
    let built = build_project(
        entry_file,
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

    let mut full_args = Vec::with_capacity(script_args.len() + 1);
    full_args.push(built.entry_file.display().to_string());
    full_args.extend(script_args.iter().cloned());

    let ms = start.elapsed().as_millis();
    println!(
        "{} compiled {} module(s) in {ms}ms — running {}",
        tag(),
        built.ts_beams.len(),
        entry_file.display()
    );

    spawn_beam_entry(&built.project.entry_module, &code_dirs, &full_args, erl_opts)
}

/// Run `tsbeam dev <entry>`: compile, run, and watch project files for changes.
pub fn run_dev(
    entry_or_dir: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    erl_opts: &ErlRunOptions,
    script_args: &[String],
) -> Result<i32> {
    let entry_file = resolve_entry_file(entry_or_dir)?;
    let watch_root = infer_watch_root(&entry_file);

    println!(
        "{} watching {} (Ctrl-C to stop)",
        tag(),
        watch_root.display()
    );

    let mut snap = snapshot_watch_tree(&watch_root);
    let mut child: Option<Child> = match build_and_spawn(
        &entry_file,
        tsconfig.clone(),
        extern_dirs,
        erl_opts,
        script_args,
    ) {
        Ok(c) => Some(c),
        Err(err) => {
            eprintln!("{} build error: {err:#}", tag());
            None
        }
    };

    let poll_interval = Duration::from_millis(250);
    loop {
        std::thread::sleep(poll_interval);

        // Reap child if it exited on its own so we report exit status cleanly.
        if let Some(c) = child.as_mut() {
            if let Ok(Some(status)) = c.try_wait() {
                let code = status.code().unwrap_or(1);
                if code == 0 {
                    println!("{} process exited cleanly (waiting for changes...)", tag());
                } else {
                    eprintln!(
                        "{} process exited with code {code} (waiting for changes...)",
                        tag()
                    );
                }
                child = None;
            }
        }

        let next_snap = snapshot_watch_tree(&watch_root);
        if let Some(changed) = first_change(&snap, &next_snap) {
            snap = next_snap;
            let rel = changed
                .strip_prefix(&watch_root)
                .unwrap_or(&changed)
                .display();
            println!("{} changed: {rel} — restarting...", tag());
            stop_child(&mut child);
            match build_and_spawn(
                &entry_file,
                tsconfig.clone(),
                extern_dirs,
                erl_opts,
                script_args,
            ) {
                Ok(c) => child = Some(c),
                Err(err) => {
                    eprintln!("{} build error: {err:#}", tag());
                    child = None;
                }
            }
        }
    }
}
