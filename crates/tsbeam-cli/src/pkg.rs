//! Bun-style npm package management wrappers (`tsbeam add`, `tsbeam remove`, `tsbeam install`).

use std::io::IsTerminal;
use std::process::{Command, Stdio};
use std::time::Instant;

use anyhow::{Context, Result, bail};

fn use_color() -> bool {
    std::env::var_os("NO_COLOR").is_none() && std::io::stdout().is_terminal()
}

fn c_bold(s: &str) -> String {
    if use_color() {
        format!("\x1b[1m{s}\x1b[0m")
    } else {
        s.to_string()
    }
}

fn c_green(s: &str) -> String {
    if use_color() {
        format!("\x1b[32m{s}\x1b[0m")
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

fn invoke_npm(label: &str, args: &[String]) -> Result<i32> {
    let start = Instant::now();
    println!(
        "{} {}",
        c_bold(&format!("tsbeam {label}")),
        c_dim(&format!("v{}", env!("CARGO_PKG_VERSION")))
    );

    let status = Command::new("npm")
        .args(args)
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .status()
        .context("failed to invoke `npm`; ensure Node.js / npm is installed and on PATH")?;

    let code = status.code().unwrap_or(1);
    let elapsed_ms = start.elapsed().as_millis();
    if code == 0 {
        println!(
            "{} {} {}",
            c_green("done"),
            label,
            c_dim(&format!("[{elapsed_ms}ms]"))
        );
    }
    Ok(code)
}

/// `tsbeam add <pkgs...> [-D/--dev]` -> `npm install [--save-dev] <pkgs...>`
pub fn run_add(packages: &[String], dev: bool) -> Result<i32> {
    if packages.is_empty() {
        bail!("specify at least one package name: `tsbeam add <pkg...>`");
    }
    let mut args = vec!["install".to_string()];
    if dev {
        args.push("--save-dev".to_string());
    }
    args.extend(packages.iter().cloned());
    invoke_npm("add", &args)
}

/// `tsbeam remove <pkgs...>` -> `npm uninstall <pkgs...>`
pub fn run_remove(packages: &[String]) -> Result<i32> {
    if packages.is_empty() {
        bail!("specify at least one package name: `tsbeam remove <pkg...>`");
    }
    let mut args = vec!["uninstall".to_string()];
    args.extend(packages.iter().cloned());
    invoke_npm("remove", &args)
}

/// `tsbeam install [args...]` (alias `i`) -> `npm install [args...]`
pub fn run_install(extra_args: &[String]) -> Result<i32> {
    let mut args = vec!["install".to_string()];
    args.extend(extra_args.iter().cloned());
    invoke_npm("install", &args)
}
