#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
NODE_BIN="${NODE_BIN:-/home/harry/.local/bin/node}"
SUNBEAM_BIN="${SUNBEAM_BIN:-$REPO_ROOT/target/debug/sunbeam}"

MODE="both"
FILTER=""
JOBS="${JOBS:-8}"
TIMEOUT_SEC="${TIMEOUT_SEC:-20}"
VERBOSE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --node-only) MODE="node"; shift ;;
    --sunbeam-only) MODE="sunbeam"; shift ;;
    --filter) FILTER="$2"; shift 2 ;;
    --jobs|-j) JOBS="$2"; shift 2 ;;
    --timeout|-t) TIMEOUT_SEC="$2"; shift 2 ;;
    --verbose|-v) VERBOSE=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

exec python3 - "$SCRIPT_DIR" "$NODE_BIN" "$SUNBEAM_BIN" "$MODE" "$FILTER" "$JOBS" "$TIMEOUT_SEC" "$VERBOSE" <<'PYEOF'
import os
import sys
import glob
import time
import shutil
import tempfile
import subprocess
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed

script_dir, node_bin, sunbeam_bin, mode, flt, jobs_s, timeout_s, verbose_s = sys.argv[1:9]
jobs = int(jobs_s)
timeout = int(timeout_s)
verbose = int(verbose_s) != 0

test_files = sorted(
    glob.glob(os.path.join(script_dir, "test/parallel/test-*.js"))
    + glob.glob(os.path.join(script_dir, "test/es-module/test-*.mjs"))
    + glob.glob(os.path.join(script_dir, "test/es-module/test-*.js"))
)
rels = [os.path.relpath(p, script_dir) for p in test_files]
if flt:
    rels = [r for r in rels if flt in r]

if not rels:
    print(f"No tests matched filter={flt!r}", file=sys.stderr)
    sys.exit(2)

def classify_error(output: str, rc: int) -> str:
    if rc == -999:
        return "TIMEOUT"
    lines = [l.strip() for l in output.splitlines() if l.strip()]
    for l in lines:
        if any(k in l for k in [
            "Uncaught ", "AssertionError", "TypeError:", "ReferenceError:",
            "RangeError:", "SyntaxError:", "Error:", "error:", "Parse",
            "Compile", "badarg", "undef", "function_clause", "case_clause",
            "Mismatched ", "Unexpected global(s)", "failed to"
        ]):
            return l[:160]
    return (lines[-1][:160] if lines else f"exit code {rc}")

def run_suite(label: str, cmd_prefix: list[str], extra_env=None):
    tmp_root = tempfile.mkdtemp(prefix=f"sunbeam-upstream-{label}-")
    t0 = time.monotonic()

    # Warm up sunbeam runtime cache once before parallel fan-out so erlc never races on rt_dir
    if label == "sunbeam" and len(rels) > 1:
        warm_env = os.environ.copy()
        warm_env["NODE_TEST_DIR"] = tmp_root
        warm_env["TEST_THREAD_ID"] = "0"
        if extra_env:
            warm_env.update(extra_env)
        try:
            subprocess.run(
                cmd_prefix + [os.path.join(script_dir, rels[0])],
                capture_output=True, text=True, timeout=max(timeout, 45), env=warm_env
            )
        except Exception:
            pass

    def run_one(idx: int, rel: str):
        path = os.path.join(script_dir, rel)
        env = os.environ.copy()
        env["NODE_TEST_DIR"] = tmp_root
        env["TEST_THREAD_ID"] = str(idx + 1)
        if extra_env:
            env.update(extra_env)
        s0 = time.monotonic()
        try:
            r = subprocess.run(
                cmd_prefix + [path],
                capture_output=True, text=True, timeout=timeout, env=env
            )
            dt = time.monotonic() - s0
            out = (r.stderr or "") + ("\n" + r.stdout if r.stdout else "")
            return (rel, r.returncode, out.strip(), dt)
        except subprocess.TimeoutExpired as e:
            dt = time.monotonic() - s0
            out = ""
            if e.stderr:
                out += e.stderr if isinstance(e.stderr, str) else e.stderr.decode("utf-8", "ignore")
            if e.stdout:
                out += "\n" + (e.stdout if isinstance(e.stdout, str) else e.stdout.decode("utf-8", "ignore"))
            return (rel, -999, f"TIMEOUT ({timeout}s)\n{out}".strip(), dt)

    results = []
    with ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = [ex.submit(run_one, i, rel) for i, rel in enumerate(rels)]
        for f in as_completed(futs):
            results.append(f.result())

    results.sort(key=lambda x: x[0])
    shutil.rmtree(tmp_root, ignore_errors=True)
    elapsed = time.monotonic() - t0

    passed = [r for r in results if r[1] == 0]
    failed = [r for r in results if r[1] != 0]
    pct = (100.0 * len(passed) / len(results)) if results else 0.0

    print(f"\n==================================================================")
    print(f" [{label}] Upstream Node.js tests: {len(passed)} / {len(results)} passed ({pct:.1f}%) in {elapsed:.1f}s")
    print(f"==================================================================")

    if failed:
        groups = defaultdict(list)
        for rel, rc, out, dt in failed:
            sig = classify_error(out, rc)
            groups[sig].append((rel, rc, out, dt))

        print(f"\nFailures grouped by root cause ({len(failed)} total across {len(groups)} groups):")
        for sig, items in sorted(groups.items(), key=lambda kv: (-len(kv[1]), kv[0])):
            print(f"\n  [{len(items)}x] {sig}")
            for rel, rc, out, dt in items:
                print(f"    - {rel} (rc={rc}, {dt:.1f}s)")
                if verbose and out:
                    for line in out.splitlines()[:12]:
                        print(f"        {line}")

    return len(passed), len(results)

exit_code = 0
if mode in ("both", "node"):
    node_ver = subprocess.check_output([node_bin, "--version"], text=True).strip()
    print(f"Running {len(rels)} official upstream Node.js tests on Node {node_ver} ({node_bin})...")
    np, nt = run_suite("node", [node_bin])
    if np != nt:
        exit_code = 1

if mode in ("both", "sunbeam"):
    print(f"\nRunning {len(rels)} official upstream Node.js tests on sunbeam ({sunbeam_bin})...")
    tp, tt = run_suite("sunbeam", [sunbeam_bin, "run"])
    if tp != tt:
        exit_code = 1

sys.exit(exit_code)
PYEOF
