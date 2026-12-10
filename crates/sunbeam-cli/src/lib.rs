//! `sb` (`sunbeam`) CLI — TypeScript-on-BEAM runtime, compiler, bundler, hot reloader, and tooling.

mod build;
mod bundle;
mod dev;
mod disasm;
mod erl;
mod init;
mod otp_types;
mod pkg;
mod reload;
mod test_runner;

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use anyhow::Result;
use clap::{Parser, Subcommand};

const KNOWN_SUBCOMMANDS: &[&str] = &[
    "run",
    "watch",
    "dev",
    "test",
    "init",
    "add",
    "remove",
    "rm",
    "install",
    "i",
    "build",
    "bundle",
    "reload",
    "check",
    "disasm",
    "gen-otp-types",
    "help",
];

const RUNNABLE_EXTENSIONS: &[&str] = &["ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs"];

const GROUPED_HELP: &str = "\
Quick Start:
  sb <file.ts> [args...]                 Run a TypeScript/JavaScript file directly on BEAM
  sb init my-app                         Scaffold a new Sunbeam project

Run & Develop:
  run <file-or-script> [-- args...]      Run a file (with --sname/--name/--cookie) or package.json script
  watch <file.ts> [--restart]            Watch files and live hot-reload BEAM modules on save (zero downtime)
  dev <file.ts> [-- args...]             Watch project files and restart automatically on save
  test [paths...]                        Discover and run tests (node --test compatible)

Project & Packages:
  init [dir]                             Scaffold package.json, tsconfig.json, sunbeam.d.ts, src/index.ts
  add <pkgs...> [-D]                     Install npm packages (npm install)
  remove <pkgs...>                       Remove npm packages (npm uninstall)
  install (alias: i)                     Install dependencies from package.json

Build, Release & Hot Reload:
  build <entry> [-o dir]                 Compile project to genuine OTP 29 .beam bytecode files
  bundle <entry> [-o dir] [--name app]   Build a self-contained production BEAM release bundle
  reload --node <n> [--cookie c] <src>   Zero-downtime hot code upgrade on a live BEAM node

Inspect & Tooling:
  check <entry>                          Parse and validate project with OXC
  disasm <file.beam>                     Disassemble a .beam file via OTP beam_disasm
  gen-otp-types [-o dir]                 Generate .d.ts declarations for all installed OTP libraries

Examples:
  sb src/index.ts --port 3000
  sb run --sname app --cookie secret src/index.ts
  sb bundle src/index.ts -o dist --name my-app
  sb reload --node app@localhost --cookie secret src/index.ts";

#[derive(Parser, Debug)]
#[command(
    name = "sunbeam",
    bin_name = "sb",
    version,
    about = "Sunbeam — TypeScript on the BEAM (Erlang/OTP 29)",
    override_usage = "sb <file.ts> [args...]\n       sb <COMMAND> [OPTIONS]",
    after_help = GROUPED_HELP
)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand, Debug)]
enum Commands {
    /// Run a TypeScript/JavaScript file on OTP 29 BEAM or a `package.json` script.
    Run {
        /// Entry file/directory or `package.json` script name.
        target: String,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
        /// Optional build/cache directory (defaults to a deterministic temp cache dir).
        #[arg(short = 'o', long = "out-dir")]
        out_dir: Option<PathBuf>,
        /// Distributed Erlang short node name (`erl -sname <SNAME>`).
        #[arg(long = "sname", conflicts_with = "name")]
        sname: Option<String>,
        /// Distributed Erlang long node name (`erl -name <NAME>`).
        #[arg(long = "name", conflicts_with = "sname")]
        name: Option<String>,
        /// Distributed Erlang magic cookie (`erl -setcookie <COOKIE>`).
        #[arg(long = "cookie")]
        cookie: Option<String>,
        /// Repeatable extra argument passed directly to `erl`.
        #[arg(long = "erl-arg")]
        erl_arg: Vec<String>,
        /// Arguments passed to the TypeScript program (`process.argv`) or package script.
        #[arg(last = true)]
        script_args: Vec<String>,
    },

    /// Watch project files and live hot-reload changed BEAM modules on save (zero downtime).
    Watch {
        /// Entry file (`.ts`, `.tsx`, `.js`, ...) or project directory.
        entry: PathBuf,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
        /// Distributed Erlang short node name (`erl -sname <SNAME>`).
        #[arg(long = "sname", conflicts_with = "name")]
        sname: Option<String>,
        /// Distributed Erlang long node name (`erl -name <NAME>`).
        #[arg(long = "name", conflicts_with = "sname")]
        name: Option<String>,
        /// Distributed Erlang magic cookie (`erl -setcookie <COOKIE>`).
        #[arg(long = "cookie")]
        cookie: Option<String>,
        /// Repeatable extra argument passed directly to `erl`.
        #[arg(long = "erl-arg")]
        erl_arg: Vec<String>,
        /// Restart the BEAM process on file changes instead of live hot reloading.
        #[arg(long = "restart")]
        restart: bool,
        /// Arguments passed to the TypeScript program (`process.argv`).
        #[arg(last = true)]
        script_args: Vec<String>,
    },

    /// Watch project files and restart automatically on save.
    Dev {
        /// Entry file (`.ts`, `.tsx`, `.js`, ...) or project directory.
        entry: PathBuf,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
        /// Distributed Erlang short node name (`erl -sname <SNAME>`).
        #[arg(long = "sname", conflicts_with = "name")]
        sname: Option<String>,
        /// Distributed Erlang long node name (`erl -name <NAME>`).
        #[arg(long = "name", conflicts_with = "sname")]
        name: Option<String>,
        /// Distributed Erlang magic cookie (`erl -setcookie <COOKIE>`).
        #[arg(long = "cookie")]
        cookie: Option<String>,
        /// Repeatable extra argument passed directly to `erl`.
        #[arg(long = "erl-arg")]
        erl_arg: Vec<String>,
        /// Arguments passed to the TypeScript program (`process.argv`).
        #[arg(last = true)]
        script_args: Vec<String>,
    },

    /// Discover and run TypeScript/JavaScript tests on Erlang/OTP 29 BEAM (`node --test` compatible).
    Test {
        /// Optional test files or directories (defaults to discovering tests in current directory).
        paths: Vec<PathBuf>,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
        /// Only run test files whose path contains this substring.
        #[arg(short = 'f', long = "filter")]
        filter: Option<String>,
        /// Stop on the first failing test file.
        #[arg(long = "bail")]
        bail: bool,
    },

    /// Scaffold a new Sunbeam project (`package.json`, `tsconfig.json`, `sunbeam.d.ts`, `src/index.ts`).
    Init {
        /// Target directory (defaults to current directory).
        dir: Option<PathBuf>,
        /// Overwrite existing files if present.
        #[arg(short = 'f', long = "force")]
        force: bool,
    },

    /// Install npm packages (`npm install [--save-dev]`).
    Add {
        /// Package names to install.
        #[arg(required = true)]
        packages: Vec<String>,
        /// Save as devDependency (`--save-dev`).
        #[arg(short = 'D', long = "dev")]
        dev: bool,
    },

    /// Remove npm packages (`npm uninstall`).
    #[command(visible_alias = "rm")]
    Remove {
        /// Package names to remove.
        #[arg(required = true)]
        packages: Vec<String>,
    },

    /// Install project dependencies (`npm install`).
    #[command(visible_alias = "i")]
    Install {
        /// Optional extra arguments forwarded to `npm install`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },

    /// Compile a TypeScript/JavaScript project to genuine `.beam` bytecode files.
    Build {
        /// Entry file (`.ts`, `.tsx`, `.js`, ...) or project directory.
        entry: PathBuf,
        /// Output directory for compiled `.beam` files (default: `./dist-beam`).
        #[arg(short = 'o', long = "out-dir", default_value = "dist-beam")]
        out_dir: PathBuf,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
        /// Skip compiling/copying the Erlang runtime `.beam` files into `<out-dir>/rt`.
        #[arg(long = "no-runtime")]
        no_runtime: bool,
    },

    /// Build a self-contained production BEAM release bundle with executable launcher.
    Bundle {
        /// Entry file (`.ts`, `.tsx`, `.js`, ...) or project directory.
        entry: PathBuf,
        /// Output directory for the release bundle (default: `./dist`).
        #[arg(short = 'o', long = "out-dir", default_value = "dist")]
        out_dir: PathBuf,
        /// Application / launcher executable name (defaults to package.json name or entry stem).
        #[arg(long = "name")]
        name: Option<String>,
        /// Release version string recorded in `manifest.json` (defaults to package.json version or `0.1.0`).
        #[arg(long = "version")]
        version: Option<String>,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
    },

    /// Perform a zero-downtime hot code upgrade on a live running BEAM node.
    Reload {
        /// Target distributed Erlang node name (e.g. `app@localhost` or `app@127.0.0.1`).
        #[arg(long = "node")]
        node: String,
        /// Distributed Erlang magic cookie matching the target node.
        #[arg(long = "cookie")]
        cookie: Option<String>,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
        /// Additional directory containing `.erl` extern modules to compile with `erlc`.
        #[arg(long = "extern-dir")]
        extern_dir: Vec<PathBuf>,
        /// Updated TS/JS entry file, project directory, or pre-built bundle directory.
        entry_or_bundle: PathBuf,
    },

    /// Parse and validate a TypeScript/JavaScript project with OXC without emitting `.beam` files.
    Check {
        /// Entry file or project directory.
        entry: PathBuf,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
    },

    /// Disassemble a `.beam` file using OTP `beam_disasm:file/1`.
    Disasm {
        /// Path to the `.beam` file.
        file: PathBuf,
    },

    /// Introspect the local Erlang/OTP installation and generate TypeScript `.d.ts` declarations for all OTP libraries.
    GenOtpTypes {
        /// Output directory or single `.d.ts` file path (default: `./otp-types`).
        #[arg(short = 'o', long = "out-dir", default_value = "otp-types")]
        out_dir: PathBuf,
    },
}

/// Return `true` when `arg` looks like a direct-execution target (`sunbeam <file.ts> [args...]`).
fn is_direct_run_shorthand(arg: &str) -> bool {
    if arg.starts_with('-') || KNOWN_SUBCOMMANDS.contains(&arg) {
        return false;
    }
    let path = Path::new(arg);
    if path.exists() {
        return true;
    }
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| RUNNABLE_EXTENSIONS.contains(&ext))
}

pub fn run_main() -> ExitCode {
    let raw_args: Vec<String> = std::env::args().collect();

    // Bun-like direct execution shorthand: `sunbeam <file.ts> [args...]`
    if raw_args.len() >= 2 && is_direct_run_shorthand(&raw_args[1]) {
        let entry = PathBuf::from(&raw_args[1]);
        let script_args = &raw_args[2..];
        let erl_opts = erl::ErlRunOptions::default();
        return match build::run_project(&entry, None, &[], None, &erl_opts, script_args) {
            Ok(code) => ExitCode::from(code as u8),
            Err(err) => {
                eprintln!("error: {err:#}");
                ExitCode::from(1)
            }
        };
    }

    let cli = Cli::parse();
    match run_cli(cli) {
        Ok(code) => ExitCode::from(code as u8),
        Err(err) => {
            eprintln!("error: {err:#}");
            ExitCode::from(1)
        }
    }
}

fn run_cli(cli: Cli) -> Result<i32> {
    match cli.command {
        Commands::Run {
            target,
            tsconfig,
            extern_dir,
            out_dir,
            sname,
            name,
            cookie,
            erl_arg,
            script_args,
        } => {
            let erl_opts = erl::ErlRunOptions {
                sname,
                name,
                cookie,
                erl_args: erl_arg,
            };
            build::run_file_or_script(
                &target,
                tsconfig,
                &extern_dir,
                out_dir,
                &erl_opts,
                &script_args,
            )
        }
        Commands::Watch {
            entry,
            tsconfig,
            extern_dir,
            sname,
            name,
            cookie,
            erl_arg,
            restart,
            script_args,
        } => {
            let erl_opts = erl::ErlRunOptions {
                sname,
                name,
                cookie,
                erl_args: erl_arg,
            };
            dev::run_watch(
                &entry,
                tsconfig,
                &extern_dir,
                &erl_opts,
                &script_args,
                restart,
                "sb watch",
            )
        }
        Commands::Dev {
            entry,
            tsconfig,
            extern_dir,
            sname,
            name,
            cookie,
            erl_arg,
            script_args,
        } => {
            let erl_opts = erl::ErlRunOptions {
                sname,
                name,
                cookie,
                erl_args: erl_arg,
            };
            dev::run_dev(&entry, tsconfig, &extern_dir, &erl_opts, &script_args, true)
        }
        Commands::Test {
            paths,
            tsconfig,
            extern_dir,
            filter,
            bail,
        } => test_runner::run_tests(&paths, tsconfig, &extern_dir, filter.as_deref(), bail),
        Commands::Init { dir, force } => {
            init::init_project(dir.as_deref(), force)?;
            Ok(0)
        }
        Commands::Add { packages, dev } => pkg::run_add(&packages, dev),
        Commands::Remove { packages } => pkg::run_remove(&packages),
        Commands::Install { args } => pkg::run_install(&args),
        Commands::Build {
            entry,
            out_dir,
            tsconfig,
            extern_dir,
            no_runtime,
        } => {
            let rt_dir = if no_runtime {
                None
            } else {
                Some(out_dir.join("rt"))
            };
            let built = build::build_project(
                &entry,
                &out_dir,
                tsconfig,
                &extern_dir,
                rt_dir.as_deref(),
                true,
            )?;
            println!(
                "Built {} TS/JS module(s) + {} .erl extern(s) into {}",
                built.ts_beams.len(),
                built.extern_beams.len(),
                built.out_dir.display()
            );
            println!("Entry module: '{}'", built.project.entry_module);
            if let Some(rt) = &built.runtime_dir {
                println!("Runtime dir:  {}", rt.display());
            }
            println!(
                "Manifest:     {}",
                built.out_dir.join("sunbeam-manifest.json").display()
            );
            Ok(0)
        }
        Commands::Bundle {
            entry,
            out_dir,
            name,
            version,
            tsconfig,
            extern_dir,
        } => {
            bundle::bundle_project(
                &entry,
                &out_dir,
                name.as_deref(),
                version.as_deref(),
                tsconfig,
                &extern_dir,
            )?;
            Ok(0)
        }
        Commands::Reload {
            node,
            cookie,
            tsconfig,
            extern_dir,
            entry_or_bundle,
        } => {
            reload::reload_node(
                &node,
                cookie.as_deref(),
                &entry_or_bundle,
                tsconfig,
                &extern_dir,
            )?;
            Ok(0)
        }
        Commands::Check { entry, tsconfig } => {
            let project = build::check_project(&entry, tsconfig)?;
            println!(
                "OK: checked {} module(s) (+ {} .erl extern(s)), entry '{}'",
                project.modules.len(),
                project.erl_externs.len(),
                project.entry_module
            );
            Ok(0)
        }
        Commands::Disasm { file } => {
            let output = disasm::run_disasm(&file)?;
            print!("{output}");
            Ok(0)
        }
        Commands::GenOtpTypes { out_dir } => {
            let summary = otp_types::generate_otp_types(&out_dir)?;
            println!(
                "Generated TypeScript declarations for {} OTP {} modules across {} applications in {}",
                summary.module_count, summary.otp_release, summary.app_count, summary.output_path
            );
            Ok(0)
        }
    }
}
