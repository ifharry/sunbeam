//! `tsbeam` CLI — TypeScript-to-BEAM compiler, runner, checker, disassembler, and OTP type generator.

mod disasm;
mod erl;
mod otp_types;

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
        Commands::Build { .. } | Commands::Run { .. } | Commands::Check { .. } => {
            anyhow::bail!("build/run/check wiring awaits tsbeam-frontend and tsbeam-codegen integration")
        }
    }
}
