//! End-to-end tests invoking the compiled `tsbeam` CLI binary across all 5 subcommands:
//! `check`, `build`, `run` (including `-- <script-args>` and non-zero exit codes),
//! `disasm`, and `gen-otp-types`.

use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

static SEQ: AtomicU64 = AtomicU64::new(0);

fn tsbeam_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_tsbeam"))
}

fn temp_dir(name: &str) -> PathBuf {
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "tsbeam_bin_test_{name}_{}_{n}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn test_cli_check_build_disasm_run_and_args() {
    let dir = temp_dir("full");
    let out_dir = dir.join("dist");

    std::fs::write(
        dir.join("ext_calc.erl"),
        "-module(ext_calc).\n-export([square/1]).\nsquare(N) -> N * N.\n",
    )
    .unwrap();

    std::fs::write(
        dir.join("main.ts"),
        r#"
import * as calc from "./ext_calc.erl";
import * as lists from "otp:lists";

const sq = calc.square(9);
const sorted = lists.sort([3, 1, 2]);
const userArgs = process.argv.slice(2);
console.log(`SQ=${sq} SORTED=${sorted.join(",")} ARGS=${userArgs.join("|")}`);
"#,
    )
    .unwrap();

    // 1. tsbeam check
    let check = Command::new(tsbeam_bin())
        .arg("check")
        .arg(dir.join("main.ts"))
        .output()
        .expect("run tsbeam check");
    assert!(
        check.status.success(),
        "check failed: {}",
        String::from_utf8_lossy(&check.stderr)
    );
    assert!(String::from_utf8_lossy(&check.stdout).contains("OK: checked 1 module(s)"));

    // 2. tsbeam build
    let build = Command::new(tsbeam_bin())
        .arg("build")
        .arg(dir.join("main.ts"))
        .arg("-o")
        .arg(&out_dir)
        .output()
        .expect("run tsbeam build");
    assert!(
        build.status.success(),
        "build failed: {}",
        String::from_utf8_lossy(&build.stderr)
    );
    let manifest_raw = std::fs::read_to_string(out_dir.join("tsbeam-manifest.json")).unwrap();
    let manifest: serde_json::Value = serde_json::from_str(&manifest_raw).unwrap();
    let entry_beam = PathBuf::from(manifest["modules"][0]["beam_file"].as_str().unwrap());
    assert!(entry_beam.is_file());
    assert!(out_dir.join("ext_calc.beam").is_file());

    // 3. tsbeam disasm
    let disasm = Command::new(tsbeam_bin())
        .arg("disasm")
        .arg(&entry_beam)
        .output()
        .expect("run tsbeam disasm");
    assert!(
        disasm.status.success(),
        "disasm failed: {}",
        String::from_utf8_lossy(&disasm.stderr)
    );
    let dis_out = String::from_utf8_lossy(&disasm.stdout);
    assert!(dis_out.contains("function '__tsbeam_init'/0"));
    assert!(dis_out.contains("function '__tsbeam_main'/0"));

    // 4. tsbeam run with `-- <script-args>`
    let run = Command::new(tsbeam_bin())
        .arg("run")
        .arg(dir.join("main.ts"))
        .arg("--")
        .arg("alpha")
        .arg("--beta")
        .output()
        .expect("run tsbeam run");
    let run_stdout = String::from_utf8_lossy(&run.stdout);
    let run_stderr = String::from_utf8_lossy(&run.stderr);
    assert!(
        run.status.success(),
        "run failed!\nstdout: {run_stdout}\nstderr: {run_stderr}"
    );
    assert!(
        run_stdout.contains("SQ=81 SORTED=1,2,3 ARGS=alpha|--beta"),
        "unexpected run output: {run_stdout}\nstderr: {run_stderr}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_cli_run_preserves_nonzero_exit_code() {
    let dir = temp_dir("exitcode");
    let script = dir.join("fail.ts");
    std::fs::write(&script, "throw new Error('intentional failure');\n").unwrap();

    let run = Command::new(tsbeam_bin())
        .arg("run")
        .arg(&script)
        .output()
        .expect("run tsbeam run");
    assert!(
        !run.status.success(),
        "expected non-zero exit code for uncaught throw"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_cli_gen_otp_types() {
    let dir = temp_dir("otp_types");
    let out_dir = dir.join("otp-dts");

    let out = Command::new(tsbeam_bin())
        .arg("gen-otp-types")
        .arg("-o")
        .arg(&out_dir)
        .output()
        .expect("run tsbeam gen-otp-types");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "gen-otp-types failed: {stderr}");
    assert!(stdout.contains("OTP 29 modules"), "stdout: {stdout}");
    assert!(out_dir.join("index.d.ts").is_file());
    assert!(out_dir.join("otp-interop.d.ts").is_file());
    assert!(out_dir.join("stdlib.d.ts").is_file());

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_cli_test_subcommand_and_disterl_flags() {
    let dir = temp_dir("test_and_disterl");

    // 1. Test `tsbeam test` discovery, pass, filter, and failure exit code
    std::fs::write(
        dir.join("math.test.ts"),
        "if (2 + 2 !== 4) throw new Error('math broken');\nconsole.log('math ok');\n",
    )
    .unwrap();
    std::fs::write(
        dir.join("fail.test.ts"),
        "throw new Error('expected test failure');\n",
    )
    .unwrap();

    // Filtered run hitting only passing test -> exit 0
    let pass_run = Command::new(tsbeam_bin())
        .arg("test")
        .arg(&dir)
        .arg("--filter")
        .arg("math.test.ts")
        .output()
        .expect("run tsbeam test --filter");
    let pass_out = String::from_utf8_lossy(&pass_run.stdout);
    let pass_err = String::from_utf8_lossy(&pass_run.stderr);
    assert!(
        pass_run.status.success(),
        "filtered tsbeam test failed!\nstdout: {pass_out}\nstderr: {pass_err}"
    );
    assert!(pass_out.contains("PASS") && pass_out.contains("1 passed, 0 failed"));

    // Unfiltered run hits both math.test.ts and fail.test.ts -> exit non-zero
    let mixed_run = Command::new(tsbeam_bin())
        .arg("test")
        .arg(&dir)
        .output()
        .expect("run tsbeam test unfiltered");
    assert!(!mixed_run.status.success());
    let mixed_out = String::from_utf8_lossy(&mixed_run.stdout);
    assert!(mixed_out.contains("1 passed, 1 failed"));

    // 2. Test `tsbeam run --sname ... --cookie ...` distributed Erlang flags!
    // Ensure epmd is running so `-sname` boots cleanly.
    let _ = Command::new("epmd").arg("-daemon").status();
    let dist_script = dir.join("node_info.ts");
    std::fs::write(
        &dist_script,
        r#"
import * as erl from "otp:erlang";
const nodeName = String(erl.node());
const cookie = String(erl.get_cookie());
console.log(`NODE=${nodeName} COOKIE=${cookie}`);
"#,
    )
    .unwrap();

    let sname = format!("tsb_cli_{}", std::process::id());
    let dist_run = Command::new(tsbeam_bin())
        .arg("run")
        .arg("--sname")
        .arg(&sname)
        .arg("--cookie")
        .arg("secret_cli_cookie")
        .arg(&dist_script)
        .output()
        .expect("run tsbeam run --sname --cookie");
    let dist_out = String::from_utf8_lossy(&dist_run.stdout);
    let dist_err = String::from_utf8_lossy(&dist_run.stderr);
    assert!(
        dist_run.status.success(),
        "disterl run failed!\nstdout: {dist_out}\nstderr: {dist_err}"
    );
    assert!(
        dist_out.contains(&format!("NODE={sname}@"))
            && dist_out.contains("COOKIE=secret_cli_cookie"),
        "unexpected disterl output!\nstdout: {dist_out}\nstderr: {dist_err}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
