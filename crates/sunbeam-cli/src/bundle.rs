//! `sunbeam bundle <entry> [-o <outdir>] [--name <app>] [--version <v>]` —
//! build a self-contained production BEAM release bundle with executable launcher.

use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use serde::Serialize;

use crate::build::{build_project, resolve_entry_file};
use crate::erl::{escape_erlang_atom, find_otp_tool};

#[derive(Debug, Serialize)]
pub struct BundleManifest {
    pub name: String,
    pub version: String,
    pub entry_file: String,
    pub entry_module: String,
    pub launcher: String,
    pub created_at_unix: u64,
    pub modules: Vec<BundleModuleEntry>,
    pub erl_externs: Vec<BundleExternEntry>,
}

#[derive(Debug, Serialize)]
pub struct BundleModuleEntry {
    pub source_path: String,
    pub module_atom: String,
    pub beam_file: String,
}

#[derive(Debug, Serialize)]
pub struct BundleExternEntry {
    pub module_atom: String,
    pub source_path: String,
    pub beam_file: String,
}

pub struct BundleSummary {
    pub name: String,
    pub version: String,
    pub out_dir: PathBuf,
    pub launcher_path: PathBuf,
    pub manifest_path: PathBuf,
    pub entry_module: String,
    pub ts_module_count: usize,
    pub extern_count: usize,
    pub elapsed_ms: u128,
}

fn use_color() -> bool {
    std::env::var_os("NO_COLOR").is_none() && std::io::stdout().is_terminal()
}

fn c_green(s: &str) -> String {
    if use_color() {
        format!("\x1b[32m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

fn c_cyan(s: &str) -> String {
    if use_color() {
        format!("\x1b[36m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

fn c_bold(s: &str) -> String {
    if use_color() {
        format!("\x1b[1m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

fn c_dim(s: &str) -> String {
    if use_color() {
        format!("\x1b[2m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

/// Sanitize an app name into a safe launcher executable filename.
fn sanitize_app_name(raw: &str) -> String {
    let base = raw.rsplit('/').next().unwrap_or(raw);
    let mut out = String::with_capacity(base.len());
    for ch in base.chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' || ch == '.' {
            out.push(ch);
        } else if ch.is_whitespace() {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches(|c| c == '-' || c == '.');
    if trimmed.is_empty() {
        "app".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Infer `(name, version)` from the nearest `package.json` walking up from `entry_file`.
fn infer_pkg_metadata(entry_file: &Path) -> (Option<String>, Option<String>) {
    let mut cur = entry_file.parent();
    while let Some(dir) = cur {
        let pkg = dir.join("package.json");
        if pkg.is_file() {
            if let Ok(raw) = std::fs::read_to_string(&pkg) {
                if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) {
                    let name = val.get("name").and_then(|v| v.as_str()).map(String::from);
                    let version = val
                        .get("version")
                        .and_then(|v| v.as_str())
                        .map(String::from);
                    return (name, version);
                }
            }
            break;
        }
        cur = dir.parent();
    }
    (None, None)
}

/// Generate the self-contained POSIX/bash launcher script for `<out_dir>/<app_name>`.
fn render_launcher_script(
    app_name: &str,
    version: &str,
    entry_module: &str,
    erl_bin_dir: Option<&Path>,
) -> String {
    let entry_atom = escape_erlang_atom(entry_module);
    // Escape `$` and `\` for double-quoted bash `-eval "..."` (module atoms contain `$mod$`).
    let entry_atom_bash = entry_atom.replace('\\', "\\\\").replace('$', "\\$");
    let fallback_path = erl_bin_dir
        .map(|d| format!("export PATH=\"$PATH:{}\"\n", d.display()))
        .unwrap_or_default();

    format!(
        r#"#!/usr/bin/env bash
set -euo pipefail

# Self-contained sunbeam BEAM release launcher ({app_name} v{version})
SOURCE="${{BASH_SOURCE[0]}}"
while [ -L "$SOURCE" ]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [[ "$SOURCE" != /* ]] && SOURCE="$DIR/$SOURCE"
done
DIR="$(cd -P "$(dirname "$SOURCE")" >/dev/null 2>&1 && pwd)"

{fallback_path}ERL_FLAGS=()
APP_ARGS=()
USE_DIST=0

while [ $# -gt 0 ]; do
  case "$1" in
    --sname)
      ERL_FLAGS+=("-sname" "$2")
      USE_DIST=1
      shift 2
      ;;
    --sname=*)
      ERL_FLAGS+=("-sname" "${{1#--sname=}}")
      USE_DIST=1
      shift
      ;;
    --name)
      ERL_FLAGS+=("-name" "$2")
      USE_DIST=1
      shift 2
      ;;
    --name=*)
      ERL_FLAGS+=("-name" "${{1#--name=}}")
      USE_DIST=1
      shift
      ;;
    --cookie)
      ERL_FLAGS+=("-setcookie" "$2")
      shift 2
      ;;
    --cookie=*)
      ERL_FLAGS+=("-setcookie" "${{1#--cookie=}}")
      shift
      ;;
    --erl-arg)
      ERL_FLAGS+=("$2")
      shift 2
      ;;
    --erl-arg=*)
      ERL_FLAGS+=("${{1#--erl-arg=}}")
      shift
      ;;
    -h|--help)
      echo "Usage: $(basename "$0") [--sname <SNAME> | --name <NAME>] [--cookie <COOKIE>] [--erl-arg <ARG>] [-- <app-args...>]"
      echo "Release: {app_name} v{version} (entry: {entry_module})"
      exit 0
      ;;
    --)
      shift
      while [ $# -gt 0 ]; do
        APP_ARGS+=("$1")
        shift
      done
      ;;
    *)
      APP_ARGS+=("$1")
      shift
      ;;
  esac
done

if [ "$USE_DIST" -eq 1 ]; then
  epmd -daemon >/dev/null 2>&1 || true
fi

CPUS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
IOT=$(( CPUS / 4 )); [ "$IOT" -lt 2 ] && IOT=2; [ "$IOT" -gt 8 ] && IOT=8
IOP=$(( CPUS / 8 )); [ "$IOP" -lt 2 ] && IOP=2; [ "$IOP" -gt 4 ] && IOP=4
SDIO=$(( CPUS * 2 )); [ "$SDIO" -lt 32 ] && SDIO=32; [ "$SDIO" -gt 128 ] && SDIO=128
ENV_FLAGS=()
if [ -n "${{SUNBEAM_ERL_FLAGS:-}}" ]; then
  read -r -a ENV_FLAGS <<< "$SUNBEAM_ERL_FLAGS"
fi

exec erl -noshell +P 1048576 +SDio "$SDIO" +IOt "$IOT" +IOp "$IOP" \
  "${{ENV_FLAGS[@]}}" "${{ERL_FLAGS[@]}}" \
  -pa "$DIR/ebin" -pa "$DIR/rt" \
  -eval "sunbeam_rt:run_entry({entry_atom_bash})" \
  -extra "$DIR/{app_name}" "${{APP_ARGS[@]}}"
"#
    )
}

/// Build a self-contained production BEAM release bundle at `out_dir`.
pub fn bundle_project(
    entry_or_dir: &Path,
    out_dir: &Path,
    name_override: Option<&str>,
    version_override: Option<&str>,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
) -> Result<BundleSummary> {
    let start = Instant::now();
    let entry_file = resolve_entry_file(entry_or_dir)?;
    let (pkg_name, pkg_version) = infer_pkg_metadata(&entry_file);

    let app_name = sanitize_app_name(
        name_override
            .or(pkg_name.as_deref())
            .or_else(|| entry_file.file_stem().and_then(|s| s.to_str()))
            .unwrap_or("app"),
    );
    let version = version_override
        .or(pkg_version.as_deref())
        .unwrap_or("0.1.0")
        .to_string();

    let ebin_dir = out_dir.join("ebin");
    let rt_dir = out_dir.join("rt");
    std::fs::create_dir_all(&ebin_dir)
        .with_context(|| format!("failed to create {}", ebin_dir.display()))?;
    std::fs::create_dir_all(&rt_dir)
        .with_context(|| format!("failed to create {}", rt_dir.display()))?;

    let built = build_project(
        &entry_file,
        &ebin_dir,
        tsconfig,
        extern_dirs,
        Some(&rt_dir),
        false,
    )?;

    let created_at_unix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);

    let modules: Vec<BundleModuleEntry> = built
        .project
        .modules
        .iter()
        .zip(built.ts_beams.iter())
        .map(|(m, bp)| {
            let rel = bp
                .strip_prefix(out_dir)
                .unwrap_or(bp)
                .display()
                .to_string();
            BundleModuleEntry {
                source_path: m.source_path.clone(),
                module_atom: m.module_atom.clone(),
                beam_file: rel,
            }
        })
        .collect();

    let erl_externs: Vec<BundleExternEntry> = built
        .extern_beams
        .iter()
        .map(|bp| {
            let mod_atom = bp
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("extern")
                .to_string();
            let src = built
                .project
                .erl_externs
                .iter()
                .find(|e| e.module_atom == mod_atom)
                .map(|e| e.source_path.clone())
                .unwrap_or_default();
            let rel = bp
                .strip_prefix(out_dir)
                .unwrap_or(bp)
                .display()
                .to_string();
            BundleExternEntry {
                module_atom: mod_atom,
                source_path: src,
                beam_file: rel,
            }
        })
        .collect();

    let manifest = BundleManifest {
        name: app_name.clone(),
        version: version.clone(),
        entry_file: built.entry_file.display().to_string(),
        entry_module: built.project.entry_module.clone(),
        launcher: app_name.clone(),
        created_at_unix,
        modules,
        erl_externs,
    };

    let manifest_path = out_dir.join("manifest.json");
    std::fs::write(&manifest_path, serde_json::to_string_pretty(&manifest)?)
        .with_context(|| format!("failed to write {}", manifest_path.display()))?;

    let erl_bin_dir = find_otp_tool("erl")
        .ok()
        .and_then(|p| p.parent().map(PathBuf::from));
    let launcher_script = render_launcher_script(
        &app_name,
        &version,
        &built.project.entry_module,
        erl_bin_dir.as_deref(),
    );
    let launcher_path = out_dir.join(&app_name);
    std::fs::write(&launcher_path, launcher_script)
        .with_context(|| format!("failed to write launcher {}", launcher_path.display()))?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&launcher_path, std::fs::Permissions::from_mode(0o755))
            .with_context(|| format!("failed to chmod +x {}", launcher_path.display()))?;
    }

    let summary = BundleSummary {
        name: app_name,
        version,
        out_dir: out_dir.to_path_buf(),
        launcher_path,
        manifest_path,
        entry_module: built.project.entry_module,
        ts_module_count: built.ts_beams.len(),
        extern_count: built.extern_beams.len(),
        elapsed_ms: start.elapsed().as_millis(),
    };

    println!(
        "{} {} {}",
        c_bold("sunbeam bundle"),
        c_cyan(&format!("{}@{}", summary.name, summary.version)),
        c_dim(&format!("[{}ms]", summary.elapsed_ms))
    );
    println!(
        "  {} {} TS/JS module(s) + {} .erl extern(s) -> {}/ebin",
        c_green("✓"),
        summary.ts_module_count,
        summary.extern_count,
        summary.out_dir.display()
    );
    println!("  {} runtime + NIF -> {}/rt", c_green("✓"), summary.out_dir.display());
    println!(
        "  {} entry -> '{}'",
        c_green("✓"),
        summary.entry_module
    );
    println!("  {} manifest -> {}", c_green("✓"), summary.manifest_path.display());
    println!("  {} launcher -> {}", c_green("✓"), summary.launcher_path.display());
    println!();
    println!("Start release:");
    println!(
        "  {} --sname {} --cookie secret",
        c_cyan(&summary.launcher_path.display().to_string()),
        summary.name
    );

    Ok(summary)
}
