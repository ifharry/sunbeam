//! `tsbeam` CLI — TypeScript-to-BEAM compiler, runner, checker, disassembler, and OTP type generator.

mod build;
mod disasm;
mod erl;
mod otp_types;
mod test_runner;

use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::Result;
use clap::{Parser, Subcommand};

#[derive(Parser, Debug)]
#[command(
    name = "tsbeam",
    version,
    about = "Compile and run TypeScript/JavaScript projects directly on Erlang/OTP 29 BEAM"
)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand, Debug)]
enum Commands {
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

    /// Compile and run a TypeScript/JavaScript entrypoint directly on Erlang/OTP 29.
    Run {
        /// Entry file (`.ts`, `.tsx`, `.js`, ...) or project directory.
        entry: PathBuf,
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
        /// Arguments passed to the TypeScript program (`process.argv`).
        #[arg(last = true)]
        script_args: Vec<String>,
    },

    /// Parse and validate a TypeScript/JavaScript project with OXC without emitting `.beam` files.
    Check {
        /// Entry file or project directory.
        entry: PathBuf,
        /// Explicit path to `tsconfig.json`.
        #[arg(long = "tsconfig")]
        tsconfig: Option<PathBuf>,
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

fn main() -> ExitCode {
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
                built.out_dir.join("tsbeam-manifest.json").display()
            );
            Ok(0)
        }
        Commands::Run {
            entry,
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
            build::run_project(&entry, tsconfig, &extern_dir, out_dir, &erl_opts, &script_args)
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
        Commands::Test {
            paths,
            tsconfig,
            extern_dir,
            filter,
            bail,
        } => test_runner::run_tests(&paths, tsconfig, &extern_dir, filter.as_deref(), bail),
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
