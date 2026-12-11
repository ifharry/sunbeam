//! `sunbeam test [paths...]`: Node.js `--test`-compatible test runner on Erlang/OTP 29 BEAM.

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Instant;

use anyhow::{Context, Result, bail};

use crate::build::build_project;
use crate::erl::{
    compile_runtime, compute_erl_vm_flags, escape_erlang_atom, find_otp_tool,
};

const TEST_EXTENSIONS: &[&str] = &["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"];
const IGNORED_DIRS: &[&str] = &[
    "node_modules",
    ".git",
    "target",
    "dist",
    "dist-beam",
    "otp-types",
    "fixtures",
];

fn has_js_ts_ext(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
        return false;
    };
    if name.ends_with(".d.ts") || name.ends_with(".d.mts") || name.ends_with(".d.cts") {
        return false;
    }
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| TEST_EXTENSIONS.contains(&ext))
}

fn matches_test_filename(path: &Path) -> bool {
    if !has_js_ts_ext(path) {
        return false;
    }
    let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
        return false;
    };
    stem.ends_with(".test")
        || stem.ends_with("_test")
        || stem.ends_with(".spec")
        || stem.starts_with("test-")
        || stem == "test"
}

fn is_inside_test_dir(path: &Path) -> bool {
    path.ancestors().skip(1).any(|anc| {
        anc.file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|n| n == "test" || n == "tests" || n == "__tests__" || n.starts_with("test-"))
    })
}

fn walk_dir(dir: &Path, explicit_dir: bool, out: &mut BTreeSet<PathBuf>) -> Result<()> {
    let entries = std::fs::read_dir(dir)
        .with_context(|| format!("failed to read directory {}", dir.display()))?;
    for entry in entries {
        let entry = entry?;
        let path = entry.path();
        if path.is_dir() {
            let dir_name = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
            if IGNORED_DIRS.contains(&dir_name) || dir_name.starts_with('.') {
                continue;
            }
            walk_dir(&path, explicit_dir, out)?;
        } else if path.is_file() {
            let include = if explicit_dir {
                matches_test_filename(&path)
                    || (has_js_ts_ext(&path) && is_inside_test_dir(&path))
            } else {
                matches_test_filename(&path)
                    || (has_js_ts_ext(&path) && is_inside_test_dir(&path))
            };
            if include {
                out.insert(path.canonicalize().unwrap_or(path));
            }
        }
    }
    Ok(())
}

/// Discover test files given CLI path arguments (or `.` when empty).
pub fn discover_test_files(paths: &[PathBuf], filter: Option<&str>) -> Result<Vec<PathBuf>> {
    let mut discovered = BTreeSet::new();
    let targets: Vec<PathBuf> = if paths.is_empty() {
        vec![PathBuf::from(".")]
    } else {
        paths.to_vec()
    };

    for target in &targets {
        if target.is_file() {
            discovered.insert(target.canonicalize().unwrap_or_else(|_| target.clone()));
        } else if target.is_dir() {
            let explicit_dir = !paths.is_empty();
            walk_dir(target, explicit_dir, &mut discovered)?;
            // If user explicitly passed a directory (e.g. `sunbeam test my-suite/`) that doesn't
            // match naming conventions, fall back to all JS/TS files inside it.
            if explicit_dir && discovered.is_empty() {
                walk_all_js_ts(target, &mut discovered)?;
            }
        } else {
            bail!("test path does not exist: {}", target.display());
        }
    }

    let mut files: Vec<PathBuf> = discovered.into_iter().collect();
    if let Some(pat) = filter {
        files.retain(|p| p.to_string_lossy().contains(pat));
    }
    Ok(files)
}

fn walk_all_js_ts(dir: &Path, out: &mut BTreeSet<PathBuf>) -> Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if path.is_dir() {
            let dir_name = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
            if IGNORED_DIRS.contains(&dir_name) || dir_name.starts_with('.') {
                continue;
            }
            walk_all_js_ts(&path, out)?;
        } else if path.is_file() && has_js_ts_ext(&path) {
            out.insert(path.canonicalize().unwrap_or(path));
        }
    }
    Ok(())
}

/// Run discovered test files on OTP 29 BEAM and return exit code (`0` iff all pass).
pub fn run_tests(
    paths: &[PathBuf],
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
    filter: Option<&str>,
    bail_on_fail: bool,
) -> Result<i32> {
    let files = discover_test_files(paths, filter)?;
    if files.is_empty() {
        eprintln!("No test files found.");
        return Ok(1);
    }

    let started = Instant::now();
    let cache_base = std::env::temp_dir().join("sunbeam-test-cache");
    let rt_dir = crate::erl::default_runtime_cache_dir();
    compile_runtime(&rt_dir)?;
    let erl = find_otp_tool("erl")?;

    let cwd = std::env::current_dir().ok();
    let mut passed = 0usize;
    let mut failed = 0usize;

    for (idx, file) in files.iter().enumerate() {
        let display_name = cwd
            .as_ref()
            .and_then(|c| file.strip_prefix(c).ok())
            .unwrap_or(file)
            .display()
            .to_string();

        let t0 = Instant::now();
        let build_dir = cache_base.join(format!("t_{}_{idx}", std::process::id()));
        let _ = std::fs::remove_dir_all(&build_dir);

        let build_res = build_project(
            file,
            &build_dir,
            tsconfig.clone(),
            extern_dirs,
            None,
            false,
        );

        let built = match build_res {
            Ok(b) => b,
            Err(err) => {
                failed += 1;
                eprintln!(
                    "FAIL {} ({}ms) [compile error]\n  {err:#}",
                    display_name,
                    t0.elapsed().as_millis()
                );
                let _ = std::fs::remove_dir_all(&build_dir);
                if bail_on_fail {
                    break;
                }
                continue;
            }
        };

        let entry_atom = escape_erlang_atom(&built.project.entry_module);
        let output = Command::new(&erl)
            .arg("-noshell")
            .args(compute_erl_vm_flags(&[]))
            .arg("-pa")
            .arg(&built.out_dir)
            .arg("-pa")
            .arg(&rt_dir)
            .arg("-eval")
            .arg(format!("sunbeam_rt:run_entry({entry_atom})"))
            .arg("-extra")
            .arg(&built.entry_file)
            .output()
            .with_context(|| format!("failed to invoke {}", erl.display()))?;

        let elapsed_ms = t0.elapsed().as_millis();
        let _ = std::fs::remove_dir_all(&build_dir);

        if output.status.success() {
            passed += 1;
            println!("PASS {display_name} ({elapsed_ms}ms)");
        } else {
            failed += 1;
            let code = output.status.code().unwrap_or(1);
            eprintln!("FAIL {display_name} (exit {code}, {elapsed_ms}ms)");
            let stdout = String::from_utf8_lossy(&output.stdout);
            let stderr = String::from_utf8_lossy(&output.stderr);
            if !stdout.trim().is_empty() {
                for line in stdout.lines() {
                    eprintln!("  stdout: {line}");
                }
            }
            if !stderr.trim().is_empty() {
                for line in stderr.lines() {
                    eprintln!("  stderr: {line}");
                }
            }
            if bail_on_fail {
                break;
            }
        }
    }

    let total = passed + failed;
    println!(
        "\nTests: {passed} passed, {failed} failed, {total} total ({:.2}s)",
        started.elapsed().as_secs_f64()
    );

    Ok(if failed == 0 { 0 } else { 1 })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_discover_test_filenames() {
        assert!(matches_test_filename(Path::new("foo.test.ts")));
        assert!(matches_test_filename(Path::new("foo_test.mjs")));
        assert!(matches_test_filename(Path::new("test-buffer.js")));
        assert!(matches_test_filename(Path::new("bar.spec.cjs")));
        assert!(!matches_test_filename(Path::new("foo.test.d.ts")));
        assert!(!matches_test_filename(Path::new("helper.ts")));
    }
}
