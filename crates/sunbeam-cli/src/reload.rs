//! `sunbeam reload --node <target_node> [--cookie <cookie>] <entry-or-bundle>` —
//! zero-downtime hot code upgrade on a live distributed Erlang/OTP 29 BEAM node.

use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

use anyhow::{Context, Result, bail};

use crate::build::build_project;
use crate::erl::{ensure_epmd_running, find_otp_tool, is_long_node_name};

static RELOAD_SEQ: AtomicU64 = AtomicU64::new(0);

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

/// Summary of a successful live hot code reload.
#[derive(Debug)]
#[allow(dead_code)]
pub struct ReloadSummary {
    pub target_node: String,
    pub upgraded_modules: Vec<String>,
    pub upgraded_servers: usize,
    pub elapsed_ms: u128,
}

/// Collect all `.beam` files to ship to the remote node.
///
/// If `entry_or_bundle` is a `sunbeam bundle` directory (containing `ebin/`), reads its `.beam`
/// files directly. Otherwise compiles the TypeScript/JavaScript project (plus `.erl` externs)
/// into a temporary directory and returns `(beam_paths, Some(temp_dir_to_cleanup))`.
fn collect_beams_for_reload(
    entry_or_bundle: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
) -> Result<(Vec<PathBuf>, Option<PathBuf>)> {
    let bundle_ebin = entry_or_bundle.join("ebin");
    if entry_or_bundle.is_dir() && bundle_ebin.is_dir() {
        let mut beams = Vec::new();
        for entry in std::fs::read_dir(&bundle_ebin)
            .with_context(|| format!("failed to read bundle ebin {}", bundle_ebin.display()))?
        {
            let path = entry?.path();
            if path.extension().and_then(|e| e.to_str()) == Some("beam") && path.is_file() {
                beams.push(path);
            }
        }
        beams.sort();
        if beams.is_empty() {
            bail!(
                "bundle directory {} contains no .beam files",
                bundle_ebin.display()
            );
        }
        return Ok((beams, None));
    }

    let seq = RELOAD_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_dir = std::env::temp_dir().join(format!(
        "sunbeam_reload_{}_{seq}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&tmp_dir);
    std::fs::create_dir_all(&tmp_dir)
        .with_context(|| format!("failed to create temp reload dir {}", tmp_dir.display()))?;

    let built = match build_project(
        entry_or_bundle,
        &tmp_dir,
        tsconfig,
        extern_dirs,
        None,
        false,
    ) {
        Ok(b) => b,
        Err(e) => {
            let _ = std::fs::remove_dir_all(&tmp_dir);
            return Err(e);
        }
    };

    let mut beams = built.ts_beams;
    beams.extend(built.extern_beams);
    Ok((beams, Some(tmp_dir)))
}

/// Compile (or load from bundle) updated `.beam` modules and hot-reload them into a live
/// running BEAM node via `rpc:call(TargetNode, sunbeam_std_hot_reload, apply_remote_upgrade, [Modules])`.
pub fn reload_node(
    target_node: &str,
    cookie: Option<&str>,
    entry_or_bundle: &Path,
    tsconfig: Option<PathBuf>,
    extern_dirs: &[PathBuf],
) -> Result<ReloadSummary> {
    let start = Instant::now();
    let (beam_files, cleanup_dir) =
        collect_beams_for_reload(entry_or_bundle, tsconfig, extern_dirs)?;

    let res = push_beam_files_to_node(target_node, cookie, &beam_files, start);

    if let Some(dir) = cleanup_dir {
        let _ = std::fs::remove_dir_all(&dir);
    }

    let summary = res?;
    println!(
        "{} {} {}",
        c_bold("sunbeam reload"),
        c_cyan(&summary.target_node),
        c_dim(&format!("[{}ms]", summary.elapsed_ms))
    );
    for m in &summary.upgraded_modules {
        println!("  {} upgraded module {}", c_green("✓"), m);
    }
    println!(
        "  {} {} module(s) reloaded, {} live GenServer(s) upgraded (zero downtime)",
        c_green("✓"),
        summary.upgraded_modules.len(),
        summary.upgraded_servers
    );

    Ok(summary)
}

/// Push an explicit slice of `.beam` files to a live distributed BEAM node via
/// `rpc:call(TargetNode, sunbeam_std_hot_reload, apply_remote_upgrade, [Modules])`
/// without printing CLI banners (reused by both `sb reload` and `sb watch`).
pub fn push_beam_files_to_node(
    target_node: &str,
    cookie: Option<&str>,
    beam_files: &[PathBuf],
    start: Instant,
) -> Result<ReloadSummary> {
    ensure_epmd_running();
    let erl = find_otp_tool("erl")?;

    let seq = RELOAD_SEQ.fetch_add(1, Ordering::Relaxed);
    let nonce = format!("{}_{seq}", std::process::id());
    let long_name = is_long_node_name(target_node);

    let mut cmd = Command::new(&erl);
    cmd.arg("-noshell").arg("-hidden");
    if long_name {
        cmd.arg("-name")
            .arg(format!("sunbeam_reloader_{nonce}@127.0.0.1"));
    } else {
        cmd.arg("-sname").arg(format!("sunbeam_reloader_{nonce}"));
    }
    if let Some(c) = cookie {
        cmd.arg("-setcookie").arg(c);
    }

    // Read target node & .beam file paths from -extra plain arguments (zero shell/quoting issues).
    let eval_code = concat!(
        "[TargetStr | Paths] = init:get_plain_arguments(), ",
        "TargetNodeStr = case string:find(TargetStr, \"@\") of ",
        "  nomatch -> ",
        "    [_SelfName, SelfHost] = string:split(atom_to_list(node()), \"@\"), ",
        "    TargetStr ++ \"@\" ++ SelfHost; ",
        "  _ -> TargetStr ",
        "end, ",
        "TargetNode = list_to_atom(TargetNodeStr), ",
        "case net_adm:ping(TargetNode) of ",
        "  pong -> ",
        "    Modules = lists:map(fun(P) -> ",
        "      {ok, Bin} = file:read_file(P), ",
        "      Mod = list_to_atom(filename:basename(P, \".beam\")), ",
        "      {Mod, P, Bin} ",
        "    end, Paths), ",
        "    case rpc:call(TargetNode, sunbeam_std_hot_reload, apply_remote_upgrade, [Modules], 30000) of ",
        "      {ok, ResMap} when is_map(ResMap) -> ",
        "        Mods = maps:get(upgraded_modules, ResMap, []), ",
        "        Srvs = maps:get(upgraded_servers, ResMap, 0), ",
        "        ModStr = string:join([atom_to_list(M) || M <- Mods], \" \"), ",
        "        io:format(\"SUNBEAM_RELOAD_OK ~s ~p ~s~n\", [TargetNodeStr, Srvs, ModStr]), ",
        "        init:stop(0); ",
        "      {badrpc, Reason} -> ",
        "        io:format(standard_error, \"SUNBEAM_RELOAD_ERR badrpc: ~p~n\", [Reason]), ",
        "        init:stop(1); ",
        "      Other -> ",
        "        io:format(standard_error, \"SUNBEAM_RELOAD_ERR ~p~n\", [Other]), ",
        "        init:stop(1) ",
        "    end; ",
        "  pang -> ",
        "    io:format(standard_error, \"SUNBEAM_RELOAD_ERR unreachable node ~s (check --node, --cookie, and epmd)~n\", [TargetNodeStr]), ",
        "    init:stop(1) ",
        "end."
    );

    cmd.arg("-eval").arg(eval_code).arg("-extra").arg(target_node);
    for bf in beam_files {
        cmd.arg(bf);
    }

    let output = cmd
        .output()
        .with_context(|| format!("failed to invoke {} for hot reload", erl.display()))?;

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);

    if !output.status.success() {
        let detail = stderr
            .lines()
            .find_map(|l| l.strip_prefix("SUNBEAM_RELOAD_ERR "))
            .unwrap_or_else(|| {
                if !stderr.trim().is_empty() {
                    stderr.trim()
                } else {
                    stdout.trim()
                }
            });
        bail!("hot reload failed for `{target_node}`: {detail}");
    }

    let ok_line = stdout
        .lines()
        .find_map(|l| l.strip_prefix("SUNBEAM_RELOAD_OK "))
        .ok_or_else(|| {
            anyhow::anyhow!(
                "unexpected reload response from `{target_node}`:\nstdout: {stdout}\nstderr: {stderr}"
            )
        })?;

    let mut parts = ok_line.split_whitespace();
    let resolved_node = parts.next().unwrap_or(target_node).to_string();
    let upgraded_servers: usize = parts.next().and_then(|s| s.parse().ok()).unwrap_or(0);
    let upgraded_modules: Vec<String> = parts.map(String::from).collect();
    let elapsed_ms = start.elapsed().as_millis();

    Ok(ReloadSummary {
        target_node: resolved_node,
        upgraded_modules,
        upgraded_servers,
        elapsed_ms,
    })
}
