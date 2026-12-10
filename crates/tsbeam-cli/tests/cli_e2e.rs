//! End-to-end tests invoking the compiled `tsbeam` CLI binary across all 5 subcommands:
//! `check`, `build`, `run` (including `-- <script-args>` and non-zero exit codes),
//! `disasm`, and `gen-otp-types`.

use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

static SEQ: AtomicU64 = AtomicU64::new(0);

fn sb_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_sb"))
}

fn sunbeam_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_sunbeam"))
}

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

#[test]
fn test_cli_shorthand_init_pkg_script_and_bundle() {
    let dir = temp_dir("phase4_dx");

    // 1. Direct shorthand execution: `tsbeam <file.ts> [args...]`
    let hello = dir.join("hello.ts");
    std::fs::write(
        &hello,
        "console.log('SHORTHAND:' + process.argv.slice(2).join(','));\n",
    )
    .unwrap();
    let short_run = Command::new(tsbeam_bin())
        .arg(&hello)
        .arg("one")
        .arg("--two")
        .arg("three")
        .output()
        .expect("run tsbeam <file.ts> shorthand");
    let short_out = String::from_utf8_lossy(&short_run.stdout);
    let short_err = String::from_utf8_lossy(&short_run.stderr);
    assert!(
        short_run.status.success(),
        "shorthand run failed!\nstdout: {short_out}\nstderr: {short_err}"
    );
    assert!(
        short_out.contains("SHORTHAND:one,--two,three"),
        "unexpected shorthand output: {short_out}"
    );

    // 2. `sb init <dir>`
    let init_dir = dir.join("my-cool-app");
    let init_out = Command::new(sb_bin())
        .arg("init")
        .arg(&init_dir)
        .output()
        .expect("run sb init");
    assert!(
        init_out.status.success(),
        "init failed: {}",
        String::from_utf8_lossy(&init_out.stderr)
    );
    assert!(init_dir.join("package.json").is_file());
    assert!(init_dir.join("tsconfig.json").is_file());
    assert!(init_dir.join("sunbeam.d.ts").is_file());
    assert!(init_dir.join("src/index.ts").is_file());

    let starter_src = std::fs::read_to_string(init_dir.join("src/index.ts")).unwrap();
    assert!(starter_src.contains("from \"sunbeam\""));
    assert!(starter_src.contains("defineServer"));
    assert!(!starter_src.contains("otp:"));

    // Verify `sb check` AND direct execution succeed on the scaffolded project
    let check_init = Command::new(sb_bin())
        .arg("check")
        .arg(&init_dir)
        .output()
        .expect("check scaffolded project");
    assert!(
        check_init.status.success(),
        "check on init project failed: {}",
        String::from_utf8_lossy(&check_init.stderr)
    );

    let run_init = Command::new(sb_bin())
        .arg(init_dir.join("src/index.ts"))
        .output()
        .expect("run scaffolded project");
    let run_init_out = String::from_utf8_lossy(&run_init.stdout);
    let run_init_err = String::from_utf8_lossy(&run_init.stderr);
    assert!(
        run_init.status.success(),
        "running scaffolded project failed!\nstdout: {run_init_out}\nstderr: {run_init_err}"
    );
    assert!(
        run_init_out.contains("sunbeam counter: 5 -> 12 (current: 12)"),
        "unexpected scaffolded output: {run_init_out}"
    );

    // 3. `tsbeam run <package.json script>`
    let pkg_dir = dir.join("pkg-scripts");
    std::fs::create_dir_all(&pkg_dir).unwrap();
    std::fs::write(
        pkg_dir.join("package.json"),
        r#"{"name":"script-demo","scripts":{"greet":"echo HELLO_FROM_SCRIPT"}}"#,
    )
    .unwrap();
    let script_run = Command::new(tsbeam_bin())
        .current_dir(&pkg_dir)
        .arg("run")
        .arg("greet")
        .arg("--")
        .arg("world")
        .output()
        .expect("run package.json script");
    let script_out = String::from_utf8_lossy(&script_run.stdout);
    let script_err = String::from_utf8_lossy(&script_run.stderr);
    assert!(
        script_run.status.success(),
        "package script run failed!\nstdout: {script_out}\nstderr: {script_err}"
    );
    assert!(
        script_out.contains("HELLO_FROM_SCRIPT world"),
        "unexpected script output: {script_out}"
    );

    // 4. `tsbeam bundle <entry> -o <bundle_dir> --name myapp --version 1.2.3`
    let bundle_src = dir.join("bundled_app.ts");
    std::fs::write(
        &bundle_src,
        r#"
import * as erl from "otp:erlang";
const nodeName = String(erl.node());
const args = process.argv.slice(2);
console.log(`BUNDLE_OK node=${nodeName} args=${args.join(",")}`);
"#,
    )
    .unwrap();
    let bundle_dir = dir.join("release-bundle");
    let bundle_cmd = Command::new(tsbeam_bin())
        .arg("bundle")
        .arg(&bundle_src)
        .arg("-o")
        .arg(&bundle_dir)
        .arg("--name")
        .arg("myapp")
        .arg("--version")
        .arg("1.2.3")
        .output()
        .expect("run tsbeam bundle");
    let bundle_err = String::from_utf8_lossy(&bundle_cmd.stderr);
    assert!(
        bundle_cmd.status.success(),
        "bundle failed!\nstderr: {bundle_err}"
    );
    assert!(bundle_dir.join("ebin").is_dir());
    assert!(bundle_dir.join("rt").is_dir());
    assert!(bundle_dir.join("manifest.json").is_file());
    let launcher = bundle_dir.join("myapp");
    assert!(launcher.is_file());

    let manifest_raw = std::fs::read_to_string(bundle_dir.join("manifest.json")).unwrap();
    let manifest: serde_json::Value = serde_json::from_str(&manifest_raw).unwrap();
    assert_eq!(manifest["name"], "myapp");
    assert_eq!(manifest["version"], "1.2.3");

    // Execute the self-contained release launcher with --sname, --cookie, and app args!
    let sname = format!("tsb_bnd_{}", std::process::id());
    let launch = Command::new(&launcher)
        .arg("--sname")
        .arg(&sname)
        .arg("--cookie")
        .arg("bundle_cookie")
        .arg("--")
        .arg("argA")
        .arg("argB")
        .output()
        .expect("run bundle launcher");
    let launch_out = String::from_utf8_lossy(&launch.stdout);
    let launch_err = String::from_utf8_lossy(&launch.stderr);
    assert!(
        launch.status.success(),
        "bundle launcher failed!\nstdout: {launch_out}\nstderr: {launch_err}"
    );
    assert!(
        launch_out.contains(&format!("BUNDLE_OK node={sname}@"))
            && launch_out.contains("args=argA,argB"),
        "unexpected launcher output!\nstdout: {launch_out}\nstderr: {launch_err}"
    );

    // 5. `tsbeam reload` cleanly reports unreachable node
    let bad_reload = Command::new(tsbeam_bin())
        .arg("reload")
        .arg("--node")
        .arg("nonexistent_tsbeam_node_99999@localhost")
        .arg("--cookie")
        .arg("nope")
        .arg(&bundle_dir)
        .output()
        .expect("run tsbeam reload on unreachable node");
    assert!(!bad_reload.status.success());
    let reload_err = String::from_utf8_lossy(&bad_reload.stderr);
    assert!(
        reload_err.contains("unreachable node") || reload_err.contains("hot reload failed"),
        "unexpected reload error: {reload_err}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_cli_live_bundle_and_zero_downtime_hot_reload() {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;

    let dir = temp_dir("live_hot_reload");
    let counter_path = dir.join("counter.ts");
    let app_path = dir.join("app.ts");
    let bundle_dir = dir.join("bundle");

    // v1 stateful GenServer
    std::fs::write(
        &counter_path,
        r#"
import type { GenServer } from "tsbeam";

export type State = { count: number; migrated: boolean };
export type Call = { type: "inc"; by: number } | { type: "status" };

export class HotCounter implements GenServer<State, Call> {
  init(start: number) {
    return { ok: { count: start, migrated: false } };
  }
  handleCall(msg: Call, _from: unknown, state: State) {
    if (msg.type === "inc") {
      const next = { ...state, count: state.count + msg.by };
      return { reply: next.count, state: next };
    }
    return { reply: { version: "v1", count: state.count, migrated: state.migrated }, state };
  }
}
"#,
    )
    .unwrap();

    // Long-lived bundled node that mutates state to 42, announces READY, waits for hot reload to v2,
    // verifies zero-downtime same PID + preserved state + v2 multiplier!
    std::fs::write(
        &app_path,
        r#"
import { GenServer, Process } from "tsbeam";
import { HotCounter } from "./counter";

const srv = GenServer.startLink(HotCounter, 10, { name: "hot_counter" });
const beforePid = String(srv.pid);
const c = srv.call({ type: "inc", by: 32 });
const s1 = srv.call({ type: "status" });
console.log(`READY pid=${beforePid} version=${s1.version} count=${c}`);

let upgraded = false;
for (let i = 0; i < 150; i++) {
  Process.sleep(100);
  const st = GenServer.call("hot_counter", { type: "status" });
  if (st.version === "v2") {
    const afterVal = GenServer.call("hot_counter", { type: "inc", by: 1 });
    const afterRef = GenServer.whereis("hot_counter");
    const afterPid = afterRef ? String(afterRef.pid) : "null";
    console.log(
      `UPGRADED same_pid=${beforePid === afterPid} version=${st.version} count=${afterVal} migrated=${st.migrated}`
    );
    upgraded = true;
    break;
  }
}

srv.stop();
if (!upgraded) {
  console.error("TIMEOUT waiting for v2 hot reload");
  process.exit(2);
}
"#,
    )
    .unwrap();

    // 1. Bundle v1 release
    let bundle_out = Command::new(tsbeam_bin())
        .arg("bundle")
        .arg(&app_path)
        .arg("-o")
        .arg(&bundle_dir)
        .arg("--name")
        .arg("hotapp")
        .arg("--version")
        .arg("1.0.0")
        .output()
        .expect("bundle v1");
    assert!(
        bundle_out.status.success(),
        "bundle v1 failed: {}",
        String::from_utf8_lossy(&bundle_out.stderr)
    );

    // 2. Boot live bundled v1 node
    let sname = format!("tsb_hot_{}", std::process::id());
    let mut child = Command::new(bundle_dir.join("hotapp"))
        .arg("--sname")
        .arg(&sname)
        .arg("--cookie")
        .arg("hot_reload_cookie")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn bundled hotapp");

    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut ready_line = String::new();
    let mut saw_ready = false;
    while reader.read_line(&mut ready_line).unwrap_or(0) > 0 {
        if ready_line.contains("READY ") && ready_line.contains("count=42") {
            saw_ready = true;
            break;
        }
        ready_line.clear();
    }
    assert!(saw_ready, "bundled node did not become ready: {ready_line}");

    // 3. Edit counter.ts to v2 (with codeChange migration + 10x increment multiplier!)
    std::fs::write(
        &counter_path,
        r#"
import type { GenServer } from "tsbeam";

export type State = { count: number; migrated: boolean };
export type Call = { type: "inc"; by: number } | { type: "status" };

export class HotCounter implements GenServer<State, Call> {
  init(start: number) {
    return { ok: { count: start, migrated: false } };
  }
  handleCall(msg: Call, _from: unknown, state: State) {
    if (msg.type === "inc") {
      const next = { ...state, count: state.count + msg.by * 10 };
      return { reply: next.count, state: next };
    }
    return { reply: { version: "v2", count: state.count, migrated: state.migrated }, state };
  }
  codeChange(_oldVsn: unknown, state: State, _extra: unknown) {
    return { ok: { ...state, migrated: true } };
  }
}
"#,
    )
    .unwrap();

    // 4. Perform LIVE zero-downtime hot reload via `tsbeam reload`!
    let reload = Command::new(tsbeam_bin())
        .arg("reload")
        .arg("--node")
        .arg(&sname)
        .arg("--cookie")
        .arg("hot_reload_cookie")
        .arg(&app_path)
        .output()
        .expect("run tsbeam reload");
    let reload_stdout = String::from_utf8_lossy(&reload.stdout);
    let reload_stderr = String::from_utf8_lossy(&reload.stderr);
    assert!(
        reload.status.success(),
        "tsbeam reload failed!\nstdout: {reload_stdout}\nstderr: {reload_stderr}"
    );
    assert!(
        reload_stdout.contains("1 live GenServer(s) upgraded"),
        "expected 1 upgraded live GenServer!\nstdout: {reload_stdout}"
    );

    // 5. Read the upgraded live node's verification line & ensure clean exit 0
    let mut rest_out = String::new();
    let mut line = String::new();
    while reader.read_line(&mut line).unwrap_or(0) > 0 {
        rest_out.push_str(&line);
        line.clear();
    }
    let status = child.wait().expect("wait for hotapp");
    assert!(
        status.success(),
        "hotapp did not exit cleanly after reload! status={status}, out={rest_out}"
    );
    assert!(
        rest_out.contains("UPGRADED same_pid=true version=v2 count=52 migrated=true"),
        "expected zero-downtime same_pid + state migration + v2 logic!\nout: {rest_out}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn test_cli_readonly_homebrew_prefix_installation() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::path::Path;

    fn copy_tree_sources(src: &Path, dst: &Path) {
        std::fs::create_dir_all(dst).unwrap();
        for entry in std::fs::read_dir(src).unwrap() {
            let entry = entry.unwrap();
            let path = entry.path();
            let name = entry.file_name();
            let target = dst.join(&name);
            if path.is_dir() {
                copy_tree_sources(&path, &target);
            } else if path.is_file() {
                let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");
                // Exclude pre-built artifacts (.beam / .so) so we prove runtime & NIF build into writable cache!
                if matches!(ext, "beam" | "so" | "dylib") {
                    continue;
                }
                std::fs::copy(&path, &target).unwrap();
            }
        }
    }

    fn set_readonly_recursive(path: &Path, readonly: bool) {
        if path.is_dir() {
            if !readonly {
                let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755));
            }
            if let Ok(entries) = std::fs::read_dir(path) {
                for entry in entries.flatten() {
                    set_readonly_recursive(&entry.path(), readonly);
                }
            }
            if readonly {
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o555)).unwrap();
            }
        } else if path.is_file() {
            let mode = if readonly { 0o444 } else { 0o644 };
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode));
        }
    }

    let root = temp_dir("homebrew_ro_prefix");
    let cellar = root.join("prefix/Cellar/sunbeam/0.2.0");
    let cellar_bin = cellar.join("bin");
    let prefix_bin = root.join("prefix/bin");
    let share_sunbeam = cellar.join("share/sunbeam");
    let share_rt = share_sunbeam.join("runtime");
    let share_types = share_sunbeam.join("types");
    let workdir = root.join("unrelated_workdir");
    let cache_dir = root.join("writable_cache");

    std::fs::create_dir_all(&cellar_bin).unwrap();
    std::fs::create_dir_all(&prefix_bin).unwrap();
    std::fs::create_dir_all(&share_types).unwrap();
    std::fs::create_dir_all(&workdir).unwrap();

    // Install `sb` + `sunbeam` into Cellar/sunbeam/0.2.0/bin and symlink prefix/bin/sb -> Cellar
    let installed_sb = cellar_bin.join("sb");
    std::fs::copy(sb_bin(), &installed_sb).unwrap();
    std::fs::set_permissions(&installed_sb, std::fs::Permissions::from_mode(0o755)).unwrap();
    let installed_sunbeam = cellar_bin.join("sunbeam");
    std::fs::copy(sunbeam_bin(), &installed_sunbeam).unwrap();
    std::fs::set_permissions(&installed_sunbeam, std::fs::Permissions::from_mode(0o755)).unwrap();
    let symlinked_bin = prefix_bin.join("sb");
    symlink("../Cellar/sunbeam/0.2.0/bin/sb", &symlinked_bin).unwrap();

    // Populate share/sunbeam/runtime/{erl,nif} and share/sunbeam/types/sunbeam.d.ts
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    copy_tree_sources(&repo_root.join("runtime/erl"), &share_rt.join("erl"));
    copy_tree_sources(&repo_root.join("runtime/nif"), &share_rt.join("nif"));
    std::fs::copy(
        repo_root.join("types/sunbeam.d.ts"),
        share_types.join("sunbeam.d.ts"),
    )
    .unwrap();

    // Lock down the entire share/sunbeam tree as strictly read-only (0555 dirs / 0444 files)
    set_readonly_recursive(&share_sunbeam, true);

    // 1. Verify `--version` matches Cargo.toml version (`sunbeam 0.2.0`)
    let ver = Command::new(&symlinked_bin)
        .arg("--version")
        .current_dir(&workdir)
        .env_remove("SUNBEAM_RUNTIME_DIR")
        .env_remove("TSBEAM_RUNTIME_DIR")
        .env("SUNBEAM_CACHE_DIR", &cache_dir)
        .output()
        .expect("run installed sb --version");
    assert!(ver.status.success());
    let ver_str = String::from_utf8_lossy(&ver.stdout);
    assert!(
        ver_str.contains(&format!("sunbeam {}", env!("CARGO_PKG_VERSION"))),
        "unexpected --version output: {ver_str}"
    );

    // 2. Run `sb init` from unrelated workdir using symlinked Homebrew binary
    let app_dir = workdir.join("my-brew-app");
    let init = Command::new(&symlinked_bin)
        .arg("init")
        .arg(&app_dir)
        .current_dir(&workdir)
        .env_remove("SUNBEAM_RUNTIME_DIR")
        .env_remove("TSBEAM_RUNTIME_DIR")
        .env("SUNBEAM_CACHE_DIR", &cache_dir)
        .output()
        .expect("run installed sb init");
    assert!(
        init.status.success(),
        "installed sb init failed: {}",
        String::from_utf8_lossy(&init.stderr)
    );
    assert!(app_dir.join("sunbeam.d.ts").is_file());

    // 3. Execute the scaffolded defineServer + Application app against the READ-ONLY prefix!
    let run = Command::new(&symlinked_bin)
        .arg(app_dir.join("src/index.ts"))
        .current_dir(&workdir)
        .env_remove("SUNBEAM_RUNTIME_DIR")
        .env_remove("TSBEAM_RUNTIME_DIR")
        .env("SUNBEAM_CACHE_DIR", &cache_dir)
        .output()
        .expect("run installed sb <file.ts>");
    let run_out = String::from_utf8_lossy(&run.stdout);
    let run_err = String::from_utf8_lossy(&run.stderr);
    assert!(
        run.status.success(),
        "installed read-only prefix run failed!\nstdout: {run_out}\nstderr: {run_err}"
    );
    assert!(
        run_out.contains("sunbeam counter: 5 -> 12 (current: 12)"),
        "unexpected output from read-only prefix: {run_out}"
    );

    // 4. Verify compiled runtime went into writable cache (versioned & hashed) and NOT read-only share/
    let rt_cache_entries: Vec<_> = std::fs::read_dir(&cache_dir)
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    assert!(
        rt_cache_entries
            .iter()
            .any(|n| n.starts_with(&format!("rt_v{}_", env!("CARGO_PKG_VERSION")))),
        "expected versioned rt cache dir in {cache_dir:?}, got {rt_cache_entries:?}"
    );
    assert!(
        !share_rt.join("nif/tsbeam_nif.so").exists(),
        "must NEVER write tsbeam_nif.so into read-only share/sunbeam/runtime"
    );

    // Restore write perms before deleting temp tree
    set_readonly_recursive(&share_sunbeam, false);
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn test_cli_sb_watch_automatic_live_hot_reload() {
    use std::io::{BufRead, BufReader};
    use std::process::Stdio;
    use std::time::{Duration, Instant};

    let dir = temp_dir("sb_watch_live");
    let src_dir = dir.join("src");
    std::fs::create_dir_all(&src_dir).unwrap();
    let worker_path = src_dir.join("worker.ts");
    let entry_path = src_dir.join("index.ts");

    std::fs::write(
        dir.join("package.json"),
        r#"{"name":"watch-demo","type":"module"}"#,
    )
    .unwrap();

    // v1 stateful defineServer actor
    std::fs::write(
        &worker_path,
        r#"
import { defineServer } from "sunbeam";

export const Worker = defineServer({
  init: (start: number) => ({ count: start }),
  calls: {
    inc: (state, by: number) => {
      const next = { count: state.count + by };
      return [next.count, next];
    },
    status: (state) => [{ version: "v1", count: state.count }, state],
  },
});
"#,
    )
    .unwrap();

    std::fs::write(
        &entry_path,
        r#"
import { Application, GenServer, Process } from "sunbeam";
import { Worker } from "./worker";

const app = Application.start({
  strategy: "one_for_one",
  children: [Worker.childSpec(10, { name: "watch_worker" })],
});

const w = Worker.connect("watch_worker");
const beforeRef = GenServer.whereis("watch_worker");
const beforePid = beforeRef ? String(beforeRef.pid) : "null";
const c = w.inc(32);
console.log(`WATCH_READY pid=${beforePid} count=${c}`);

let upgraded = false;
for (let i = 0; i < 150; i++) {
  Process.sleep(100);
  const st = w.status();
  if (st.version === "v2") {
    const afterVal = w.inc(5);
    const afterRef = GenServer.whereis("watch_worker");
    const afterPid = afterRef ? String(afterRef.pid) : "null";
    console.log(
      `WATCH_UPGRADED same_pid=${beforePid === afterPid} version=${st.version} count=${afterVal}`
    );
    upgraded = true;
    break;
  }
}

app.stop();
if (!upgraded) {
  console.error("TIMEOUT waiting for sb watch live hot reload");
  process.exit(2);
}
"#,
    )
    .unwrap();

    // Start `sb watch` with zero manual node/cookie flags!
    let mut watch_child = Command::new(sb_bin())
        .arg("watch")
        .arg(&entry_path)
        .env("NO_COLOR", "1")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn sb watch");

    let stdout = watch_child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut line = String::new();
    let mut saw_ready = false;
    while reader.read_line(&mut line).unwrap_or(0) > 0 {
        if line.contains("WATCH_READY ") && line.contains("count=42") {
            saw_ready = true;
            break;
        }
        line.clear();
    }
    assert!(saw_ready, "sb watch node did not print WATCH_READY: {line}");

    // 1. Save a temporary syntax error — sb watch must NOT kill the running BEAM node!
    std::fs::write(&worker_path, "export const Worker = (((;\n").unwrap();
    std::thread::sleep(Duration::from_millis(400));

    // 2. Save valid v2 worker.ts (inc doubles `by`, version = "v2")
    std::fs::write(
        &worker_path,
        r#"
import { defineServer } from "sunbeam";

export const Worker = defineServer({
  init: (start: number) => ({ count: start }),
  calls: {
    inc: (state, by: number) => {
      const next = { count: state.count + by * 2 };
      return [next.count, next];
    },
    status: (state) => [{ version: "v2", count: state.count }, state],
  },
});
"#,
    )
    .unwrap();

    // Wait for `sb watch` to auto-detect, hot-reload, and for the live actor to print WATCH_UPGRADED
    let mut saw_hot_reloaded = false;
    let mut saw_upgraded = false;
    let mut collected = String::new();
    let deadline = Instant::now() + Duration::from_secs(15);

    while Instant::now() < deadline {
        line.clear();
        let n = reader.read_line(&mut line).unwrap_or(0);
        if n == 0 {
            break;
        }
        collected.push_str(&line);
        if line.contains("hot-reloaded") {
            saw_hot_reloaded = true;
        }
        if line.contains("WATCH_UPGRADED same_pid=true version=v2 count=52") {
            saw_upgraded = true;
        }
        if saw_hot_reloaded && saw_upgraded {
            break;
        }
    }

    // Wait briefly so the child BEAM node finishes `app.stop()` cleanly, then stop `sb watch`.
    std::thread::sleep(Duration::from_millis(150));
    let _ = watch_child.kill();
    let _ = watch_child.wait();

    assert!(
        saw_hot_reloaded,
        "expected `hot-reloaded` output from sb watch!\noutput:\n{collected}"
    );
    assert!(
        saw_upgraded,
        "expected live zero-downtime upgrade with preserved PID & state (42 -> 52)!\noutput:\n{collected}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
