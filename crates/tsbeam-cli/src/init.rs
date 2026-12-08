//! `tsbeam init [dir]` — scaffold a new TypeScript-on-BEAM project.

use std::io::IsTerminal;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

/// Embedded `types/tsbeam.d.ts` so `tsbeam init` works standalone from any directory.
const EMBEDDED_TSBEAM_DTS: &str = include_str!("../../../types/tsbeam.d.ts");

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

fn c_dim(s: &str) -> String {
    if use_color() {
        format!("\x1b[2m{s}\x1b[0m")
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

/// Sanitize a directory name into a valid npm `package.json` `"name"`.
fn sanitize_package_name(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        let c = ch.to_ascii_lowercase();
        if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
            out.push(c);
        } else if ch.is_whitespace() {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches(|c| c == '-' || c == '.');
    if trimmed.is_empty() {
        "tsbeam-app".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Locate the freshest `types/tsbeam.d.ts` on disk (checking Homebrew/release `share/tsbeam/types`,
/// `libexec/types`, and dev checkouts), falling back to the compiled-in `EMBEDDED_TSBEAM_DTS`.
fn load_tsbeam_dts() -> String {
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
                "../share/tsbeam/types/tsbeam.d.ts",
                "../libexec/types/tsbeam.d.ts",
                "types/tsbeam.d.ts",
            ] {
                let candidate = exe_dir.join(rel);
                if candidate.is_file() {
                    if let Ok(content) = std::fs::read_to_string(&candidate) {
                        return content;
                    }
                }
            }
        }

        for exe_dir in &exe_dirs {
            let mut cur = Some(exe_dir.as_path());
            while let Some(dir) = cur {
                let candidate = dir.join("types/tsbeam.d.ts");
                if candidate.is_file() {
                    if let Ok(content) = std::fs::read_to_string(&candidate) {
                        return content;
                    }
                }
                cur = dir.parent();
            }
        }
    }
    let manifest_dts = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../types/tsbeam.d.ts");
    if manifest_dts.is_file() {
        if let Ok(content) = std::fs::read_to_string(&manifest_dts) {
            return content;
        }
    }
    EMBEDDED_TSBEAM_DTS.to_string()
}

fn write_scaffold_file(path: &Path, content: &str, force: bool) -> Result<bool> {
    if path.exists() && !force {
        return Ok(false);
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .with_context(|| format!("failed to create directory {}", parent.display()))?;
    }
    std::fs::write(path, content)
        .with_context(|| format!("failed to write {}", path.display()))?;
    Ok(true)
}

/// Scaffold a clean `tsbeam` project in `target_dir` (defaults to `.`).
pub fn init_project(target_dir: Option<&Path>, force: bool) -> Result<PathBuf> {
    let dir = match target_dir {
        Some(p) => p.to_path_buf(),
        None => std::env::current_dir().context("failed to determine current directory")?,
    };

    std::fs::create_dir_all(&dir)
        .with_context(|| format!("failed to create project directory {}", dir.display()))?;

    let canonical = dir.canonicalize().unwrap_or_else(|_| dir.clone());
    let dir_name = canonical
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("tsbeam-app");
    let pkg_name = sanitize_package_name(dir_name);

    let package_json = format!(
        r#"{{
  "name": "{pkg_name}",
  "version": "0.1.0",
  "private": true,
  "type": "module",
  "main": "src/index.ts",
  "scripts": {{
    "start": "tsbeam src/index.ts",
    "dev": "tsbeam dev src/index.ts",
    "build": "tsbeam build src/index.ts -o dist-beam",
    "bundle": "tsbeam bundle src/index.ts -o dist --name {pkg_name}",
    "check": "tsbeam check src/index.ts",
    "test": "tsbeam test"
  }}
}}
"#
    );

    let tsconfig_json = r#"{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "bundler",
    "strict": true,
    "noEmit": true,
    "skipLibCheck": true,
    "esModuleInterop": true
  },
  "include": ["src/**/*", "tsbeam.d.ts"]
}
"#;

    let starter_index = r#"import { GenServer, Supervisor } from "tsbeam";

type CounterCall = { type: "inc"; by: number } | { type: "get" };
type CounterCast = { type: "reset" };

class Counter implements GenServer<number, CounterCall, CounterCast> {
  init(initial: number) {
    return { ok: initial };
  }

  handleCall(msg: CounterCall, _from: unknown, count: number) {
    if (msg.type === "inc") {
      const next = count + msg.by;
      return { reply: next, state: next };
    }
    return { reply: count, state: count };
  }

  handleCast(msg: CounterCast, _count: number) {
    if (msg.type === "reset") {
      return { noreply: 0 };
    }
    return { noreply: _count };
  }
}

const sup = Supervisor.startLink({
  strategy: "one_for_one",
  children: [GenServer.childSpec(Counter, 0, { name: "counter" })],
});

const a = GenServer.call<number>("counter", { type: "inc", by: 5 });
const b = GenServer.call<number>("counter", { type: "inc", by: 7 });
const current = GenServer.call<number>("counter", { type: "get" });

console.log(`tsbeam GenServer counter: ${a} -> ${b} (current: ${current})`);

sup.stop();
"#;

    let tsbeam_dts = load_tsbeam_dts();

    let files: &[(&str, &str)] = &[
        ("package.json", &package_json),
        ("tsconfig.json", tsconfig_json),
        ("tsbeam.d.ts", &tsbeam_dts),
        ("src/index.ts", starter_index),
    ];

    println!(
        "{} {}",
        c_bold("tsbeam init"),
        c_dim(&format!("v{}", env!("CARGO_PKG_VERSION")))
    );
    println!();

    for (rel, content) in files {
        let full = dir.join(rel);
        if write_scaffold_file(&full, content, force)? {
            println!("  {} {rel}", c_green("+"));
        } else {
            println!("  {} {rel} {}", c_dim("~"), c_dim("(exists, skipped)"));
        }
    }

    println!();
    println!("Next steps:");
    if let Some(p) = target_dir {
        if p != Path::new(".") {
            println!("  {}", c_cyan(&format!("cd {}", p.display())));
        }
    }
    println!("  {}", c_cyan("tsbeam src/index.ts"));
    println!("  {}", c_cyan("tsbeam dev src/index.ts"));

    Ok(canonical)
}
