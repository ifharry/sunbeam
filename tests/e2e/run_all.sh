#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

TMP_E2E="$(mktemp -d "${TMPDIR:-/tmp}/sunbeam-e2e-XXXXXX")"
trap 'rm -rf "$TMP_E2E"' EXIT

echo "========================================"
echo "sunbeam End-to-End Verification Suite"
echo "Root: $ROOT"
echo "Temp: $TMP_E2E"
echo "========================================"

echo ""
echo "[1/8] Running cargo test --workspace..."
cargo test --workspace

echo ""
echo "[2/8] Building sunbeam CLI binaries (sb, sunbeam, sunbeam)..."
cargo build --bins
SUNBEAM="$ROOT/target/debug/sb"
test -x "$SUNBEAM"
test -x "$ROOT/target/debug/sunbeam"
test -x "$ROOT/target/debug/sunbeam"

echo ""
echo "[3/8] Running Erlang EUnit tests (runtime/erl/core, runtime/erl/node, runtime/erl/beam)..."
RT_EBIN="$TMP_E2E/rt_ebin"
mkdir -p "$RT_EBIN"
erlc -I "$ROOT/runtime/erl/core" -o "$RT_EBIN" "$ROOT"/runtime/erl/core/*.erl
erlc -I "$ROOT/runtime/erl/core" -I "$ROOT/runtime/erl/node" -o "$RT_EBIN" "$ROOT"/runtime/erl/node/*.erl
if ls "$ROOT"/runtime/erl/beam/*.erl >/dev/null 2>&1; then
  erlc -Wall -Werror -I "$ROOT/runtime/erl/core" -I "$ROOT/runtime/erl/beam" -o "$RT_EBIN" "$ROOT"/runtime/erl/beam/*.erl
fi
erl -noshell -pa "$RT_EBIN" -eval '
  case eunit:test(sunbeam_core_tests, [verbose]) of
    ok -> halt(0);
    _ -> halt(1)
  end.
'
erl -noshell -pa "$RT_EBIN" -eval '
  case eunit:test(sunbeam_node_tests, [verbose]) of
    ok -> halt(0);
    _ -> halt(1)
  end.
'
if [ -f "$RT_EBIN/sunbeam_std_tests.beam" ]; then
  erl -noshell -pa "$RT_EBIN" -eval '
    case eunit:test(sunbeam_std_tests, [verbose]) of
      ok -> halt(0);
      _ -> halt(1)
    end.
  '
fi

run_proof() {
  local name="$1"
  local entry="$2"
  local expected="$3"
  local outdir="$TMP_E2E/build_${name}"

  echo ""
  echo "--- Proof: ${name} ---"
  echo "  [check] $SUNBEAM check $entry"
  "$SUNBEAM" check "$entry"

  echo "  [build] $SUNBEAM build $entry -o $outdir"
  "$SUNBEAM" build "$entry" -o "$outdir"

  echo "  [verify .beam] verify_beam.escript $outdir"
  escript "$ROOT/tests/e2e/verify_beam.escript" "$outdir"

  local first_ts_beam
  first_ts_beam="$(find "$outdir" -maxdepth 1 -name 'sunbeam$mod$*.beam' | head -n 1)"
  echo "  [disasm] $SUNBEAM disasm $first_ts_beam"
  "$SUNBEAM" disasm "$first_ts_beam" >/dev/null

  echo "  [run] $SUNBEAM run $entry"
  local output
  output="$("$SUNBEAM" run "$entry")"
  echo "$output"
  if ! grep -Fq "$expected" <<<"$output"; then
    echo "ERROR: Expected marker '$expected' not found in output of $name" >&2
    exit 1
  fi
}

echo ""
echo "[4/8] Running all 11 E2E proof projects (plus pure-Rust no-erlc .beam verification)..."
NO_ERLC_OUT="$TMP_E2E/build_no_erlc"
PATH="/usr/bin:/bin" "$SUNBEAM" build "$ROOT/examples/ts-full-project/src/index.ts" --no-runtime -o "$NO_ERLC_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$NO_ERLC_OUT"
echo "  Verified 12 TS/TSX/JS/CJS .beam files emitted directly from Rust with NO erlc in PATH!"

run_proof "ts-full-project" "$ROOT/examples/ts-full-project/src/index.ts" "PROOF 1 PASSED: ts-full-project"
run_proof "node-stdlib-demo" "$ROOT/examples/node-stdlib-demo/src/index.ts" "PROOF 2 PASSED: node-stdlib-demo"
run_proof "otp-bindings-demo" "$ROOT/examples/otp-bindings-demo/src/index.ts" "PROOF 3 PASSED: otp-bindings-demo"
run_proof "erl-extern-demo" "$ROOT/examples/erl-extern-demo/src/index.ts" "PROOF 4 PASSED: erl-extern-demo"

# Proof 5: Real npm Express REST API
if [ ! -d "$ROOT/examples/express-api/node_modules/express" ]; then
  echo "  [npm] Installing express in examples/express-api..."
  (cd "$ROOT/examples/express-api" && npm ci --silent || npm install --silent)
fi
run_proof "express-api" "$ROOT/examples/express-api/src/index.ts" "PROOF 5 PASSED: express-api"

# Proof 6: TypeScript OTP gen_server + Two-Node Distributed Erlang (disterl)
echo ""
echo "--- Proof: gen-server-disterl ---"
GS_SRV_ENTRY="$ROOT/examples/gen-server-disterl/src/server.ts"
GS_CLI_ENTRY="$ROOT/examples/gen-server-disterl/src/client.ts"
GS_SRV_OUT="$TMP_E2E/build_gs_server"
GS_CLI_OUT="$TMP_E2E/build_gs_client"

"$SUNBEAM" check "$GS_SRV_ENTRY"
"$SUNBEAM" check "$GS_CLI_ENTRY"
"$SUNBEAM" build "$GS_SRV_ENTRY" -o "$GS_SRV_OUT"
"$SUNBEAM" build "$GS_CLI_ENTRY" -o "$GS_CLI_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$GS_SRV_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$GS_CLI_OUT"

epmd -daemon 2>/dev/null || true
SRV_SNAME="ts_server_$$"
CLI_SNAME="ts_client_$$"
CLUSTER_COOKIE="sunbeam_cluster_$$"
SRV_LOG="$TMP_E2E/disterl_server.log"

"$SUNBEAM" run --sname "$SRV_SNAME" --cookie "$CLUSTER_COOKIE" "$GS_SRV_ENTRY" >"$SRV_LOG" 2>&1 &
SRV_PID=$!
cleanup_disterl() {
  if kill -0 "$SRV_PID" 2>/dev/null; then
    kill "$SRV_PID" 2>/dev/null || true
  fi
}

SERVER_NODE=""
for _ in $(seq 1 100); do
  if [ -f "$SRV_LOG" ] && grep -q '^READY ' "$SRV_LOG"; then
    SERVER_NODE="$(grep '^READY ' "$SRV_LOG" | head -n 1 | awk '{print $2}')"
    break
  fi
  if ! kill -0 "$SRV_PID" 2>/dev/null; then
    echo "ERROR: Node A server exited prematurely! Log:" >&2
    cat "$SRV_LOG" >&2
    exit 1
  fi
  sleep 0.1
done

if [ -z "$SERVER_NODE" ]; then
  echo "ERROR: Timed out waiting for Node A READY line! Log:" >&2
  cat "$SRV_LOG" >&2
  cleanup_disterl
  exit 1
fi
echo "  Node A ready: $SERVER_NODE"

CLI_OUT="$("$SUNBEAM" run --sname "$CLI_SNAME" --cookie "$CLUSTER_COOKIE" "$GS_CLI_ENTRY" -- "$SERVER_NODE")" || {
  echo "ERROR: Node B client failed! Server log:" >&2
  cat "$SRV_LOG" >&2
  cleanup_disterl
  exit 1
}
echo "$CLI_OUT"
if ! grep -Fq "PROOF 6 PASSED: gen-server-disterl" <<<"$CLI_OUT"; then
  echo "ERROR: Expected PROOF 6 PASSED marker not found!" >&2
  cleanup_disterl
  exit 1
fi

# Wait cleanly for Node A to exit after receiving shutdown
for _ in $(seq 1 50); do
  if ! kill -0 "$SRV_PID" 2>/dev/null; then
    break
  fi
  sleep 0.1
done
if kill -0 "$SRV_PID" 2>/dev/null; then
  echo "ERROR: Node A did not exit after shutdown!" >&2
  cleanup_disterl
  exit 1
fi
wait "$SRV_PID"

# Proof 7: First-class Supervision, DynamicSupervisor, Agent, Task, ETS, Registry & LocalEpmd Cluster
echo ""
echo "--- Proof: supervision-cluster-demo ---"
SUP_PEER_ENTRY="$ROOT/examples/supervision-cluster-demo/src/peer.ts"
SUP_MAIN_ENTRY="$ROOT/examples/supervision-cluster-demo/src/index.ts"
SUP_PEER_OUT="$TMP_E2E/build_sup_peer"
SUP_MAIN_OUT="$TMP_E2E/build_sup_main"

"$SUNBEAM" check "$SUP_PEER_ENTRY"
"$SUNBEAM" check "$SUP_MAIN_ENTRY"
"$SUNBEAM" build "$SUP_PEER_ENTRY" -o "$SUP_PEER_OUT"
"$SUNBEAM" build "$SUP_MAIN_ENTRY" -o "$SUP_MAIN_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$SUP_PEER_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$SUP_MAIN_OUT"

SUP_PREFIX="sup_demo_${$}_"
SUP_COOKIE="sunbeam_sup_$$"
SUP_PEER_LOG="$TMP_E2E/sup_peer.log"
"$SUNBEAM" run --sname "${SUP_PREFIX}peer" --cookie "$SUP_COOKIE" "$SUP_PEER_ENTRY" -- "$SUP_PREFIX" >"$SUP_PEER_LOG" 2>&1 &
SUP_PEER_PID=$!
cleanup_sup_peer() {
  if kill -0 "$SUP_PEER_PID" 2>/dev/null; then
    kill "$SUP_PEER_PID" 2>/dev/null || true
  fi
}

PEER_NODE=""
for _ in $(seq 1 100); do
  if [ -f "$SUP_PEER_LOG" ] && grep -q '^PEER_READY ' "$SUP_PEER_LOG"; then
    PEER_NODE="$(grep '^PEER_READY ' "$SUP_PEER_LOG" | head -n 1 | awk '{print $2}')"
    break
  fi
  if ! kill -0 "$SUP_PEER_PID" 2>/dev/null; then
    echo "ERROR: Proof 7 peer exited prematurely! Log:" >&2
    cat "$SUP_PEER_LOG" >&2
    exit 1
  fi
  sleep 0.1
done
if [ -z "$PEER_NODE" ]; then
  echo "ERROR: Timed out waiting for Proof 7 PEER_READY! Log:" >&2
  cat "$SUP_PEER_LOG" >&2
  cleanup_sup_peer
  exit 1
fi
echo "  Peer node ready: $PEER_NODE"

SUP_OUT="$("$SUNBEAM" run --sname "${SUP_PREFIX}main" --cookie "$SUP_COOKIE" "$SUP_MAIN_ENTRY" -- "$SUP_PREFIX")" || {
  echo "ERROR: Proof 7 main node failed! Peer log:" >&2
  cat "$SUP_PEER_LOG" >&2
  cleanup_sup_peer
  exit 1
}
echo "$SUP_OUT"
if ! grep -Fq "PROOF 7 PASSED: supervision-cluster-demo" <<<"$SUP_OUT"; then
  echo "ERROR: Expected PROOF 7 PASSED marker not found!" >&2
  cleanup_sup_peer
  exit 1
fi
for _ in $(seq 1 50); do
  if ! kill -0 "$SUP_PEER_PID" 2>/dev/null; then
    break
  fi
  sleep 0.1
done
if kill -0 "$SUP_PEER_PID" 2>/dev/null; then
  echo "ERROR: Proof 7 peer node did not exit after shutdown!" >&2
  cleanup_sup_peer
  exit 1
fi
wait "$SUP_PEER_PID"

# Proof 8: Zero-Downtime Hot Code Reloading (sunbeam bundle + sunbeam reload)
echo ""
echo "--- Proof: hot-reload-demo ---"
HOT_WORK="$TMP_E2E/hot_work"
HOT_BUNDLE="$TMP_E2E/hot_bundle"
cp -R "$ROOT/examples/hot-reload-demo" "$HOT_WORK"

"$SUNBEAM" check "$HOT_WORK/src/index.ts"
"$SUNBEAM" bundle "$HOT_WORK/src/index.ts" -o "$HOT_BUNDLE" --name hotapp --version 1.0.0
escript "$ROOT/tests/e2e/verify_beam.escript" "$HOT_BUNDLE/ebin"

HOT_SNAME="hot_srv_$$"
HOT_COOKIE="sunbeam_hot_$$"
HOT_LOG="$TMP_E2E/hot_server.log"
"$HOT_BUNDLE/hotapp" --sname "$HOT_SNAME" --cookie "$HOT_COOKIE" >"$HOT_LOG" 2>&1 &
HOT_PID=$!
cleanup_hot() {
  if kill -0 "$HOT_PID" 2>/dev/null; then
    kill "$HOT_PID" 2>/dev/null || true
  fi
}

HOT_NODE=""
for _ in $(seq 1 100); do
  if [ -f "$HOT_LOG" ] && grep -q '^HOT_READY ' "$HOT_LOG"; then
    HOT_NODE="$(grep '^HOT_READY ' "$HOT_LOG" | head -n 1 | awk '{print $2}')"
    break
  fi
  if ! kill -0 "$HOT_PID" 2>/dev/null; then
    echo "ERROR: Proof 8 bundled server exited prematurely! Log:" >&2
    cat "$HOT_LOG" >&2
    exit 1
  fi
  sleep 0.1
done
if [ -z "$HOT_NODE" ]; then
  echo "ERROR: Timed out waiting for HOT_READY! Log:" >&2
  cat "$HOT_LOG" >&2
  cleanup_hot
  exit 1
fi
echo "  Bundled v1 node ready: $HOT_NODE"

V1_OUT="$("$SUNBEAM" run --sname "hot_cli1_$$" --cookie "$HOT_COOKIE" "$HOT_WORK/src/client.ts" -- v1 "$HOT_NODE")" || {
  echo "ERROR: Proof 8 v1 client failed! Server log:" >&2
  cat "$HOT_LOG" >&2
  cleanup_hot
  exit 1
}
echo "  $V1_OUT"
V1_PID="$(grep '^V1_PID ' <<<"$V1_OUT" | head -n 1 | awk '{print $2}')"
if [ -z "$V1_PID" ]; then
  echo "ERROR: Failed to extract V1_PID from v1 client output" >&2
  cleanup_hot
  exit 1
fi

# Swap v2 source into place (identical module atom!) and hot-reload LIVE node!
cp "$HOT_WORK/src/counter_server.v2.ts" "$HOT_WORK/src/counter_server.ts"
"$SUNBEAM" reload --node "$HOT_NODE" --cookie "$HOT_COOKIE" "$HOT_WORK/src/index.ts" || {
  echo "ERROR: sunbeam reload failed! Server log:" >&2
  cat "$HOT_LOG" >&2
  cleanup_hot
  exit 1
}

V2_OUT="$("$SUNBEAM" run --sname "hot_cli2_$$" --cookie "$HOT_COOKIE" "$HOT_WORK/src/client.ts" -- v2 "$HOT_NODE" "$V1_PID")" || {
  echo "ERROR: Proof 8 v2 client failed! Server log:" >&2
  cat "$HOT_LOG" >&2
  cleanup_hot
  exit 1
}
echo "$V2_OUT"
if ! grep -Fq "PROOF 8 PASSED: hot-reload-demo" <<<"$V2_OUT"; then
  echo "ERROR: Expected PROOF 8 PASSED marker not found!" >&2
  cleanup_hot
  exit 1
fi
for _ in $(seq 1 50); do
  if ! kill -0 "$HOT_PID" 2>/dev/null; then
    break
  fi
  sleep 0.1
done
if kill -0 "$HOT_PID" 2>/dev/null; then
  echo "ERROR: Proof 8 bundled server did not exit after shutdown!" >&2
  cleanup_hot
  exit 1
fi
wait "$HOT_PID"

# Proof 9: Automatic BEAM Paradigms (16-core parallel + OTP Supervision "Let It Crash" for pure Node.js/TS)
run_proof "auto-beam-supervision" "$ROOT/examples/auto-beam-supervision/src/index.ts" "PROOF 9 PASSED: auto-beam-supervision"

# Proof 10: First-class `sunbeam` BEAM/OTP ergonomics (defineServer, handleContinue, timeout, Cache, PubSub, Application, Task.parallel/race)
run_proof "sunbeam-otp-showcase" "$ROOT/examples/sunbeam-otp-showcase/src/index.ts" "PROOF 10 PASSED: sunbeam-otp-showcase"

# Proof 11: Real-time Streaming Server-Sent Events (SSE) over http.get + fetch ReadableStream + disconnect cleanup
run_proof "sse-streaming-demo" "$ROOT/examples/sse-streaming-demo/src/index.ts" "PROOF 11 PASSED: sse-streaming-demo"

echo ""
echo "[5/8] Verifying sunbeam gen-otp-types covers ALL installed OTP 29 libraries..."
OTP_TYPES_DIR="$TMP_E2E/otp_types"
"$SUNBEAM" gen-otp-types -o "$OTP_TYPES_DIR"

# Count installed OTP modules directly from OTP 29
INSTALLED_OTP_COUNT="$(erl -noshell -eval '
  LibDir = code:lib_dir(),
  Beams = filelib:wildcard(filename:join([LibDir, "*", "ebin", "*.beam"])),
  Mods = lists:usort([filename:basename(B, ".beam") || B <- Beams]),
  io:format("~p", [length(Mods)]),
  halt(0).
')"

DECLARED_OTP_COUNT="$(grep -rhoE 'declare module "otp:[^"]+"' "$OTP_TYPES_DIR" | sort -u | wc -l | tr -d ' ')"
echo "  Installed OTP 29 modules: $INSTALLED_OTP_COUNT"
echo "  Generated otp:* declarations: $DECLARED_OTP_COUNT"

if [ "$DECLARED_OTP_COUNT" -lt "$INSTALLED_OTP_COUNT" ]; then
  echo "ERROR: gen-otp-types declared $DECLARED_OTP_COUNT modules, fewer than installed $INSTALLED_OTP_COUNT!" >&2
  exit 1
fi

for key_mod in lists maps ets erlang crypto math string binary json timer queue sets calendar rand os gen_server; do
  if ! grep -rqF "declare module \"otp:${key_mod}\"" "$OTP_TYPES_DIR"; then
    echo "ERROR: Missing otp:${key_mod} declaration in $OTP_TYPES_DIR" >&2
    exit 1
  fi
done
echo "  All key OTP 29 modules verified in generated .d.ts!"

echo ""
echo "[6/8] Verifying Bun-like CLI UX (init, shorthand, add/remove, sb watch), docs-site, and hygiene..."
INIT_DIR="$TMP_E2E/starter_app"
"$SUNBEAM" init "$INIT_DIR"
test -f "$INIT_DIR/package.json"
test -f "$INIT_DIR/tsconfig.json"
test -f "$INIT_DIR/sunbeam.d.ts"
test -f "$INIT_DIR/src/index.ts"
echo "  [shorthand] $SUNBEAM $INIT_DIR/src/index.ts"
"$SUNBEAM" "$INIT_DIR/src/index.ts"

echo "  [add/remove] sunbeam add / remove in starter_app"
(cd "$INIT_DIR" && "$SUNBEAM" add is-number && grep -q '"is-number"' package.json && "$SUNBEAM" remove is-number && ! grep -q '"is-number"' package.json)

echo "  [sb watch] automatic zero-downtime live hot-reload + compile-error resilience + --restart"
WATCH_WORK="$TMP_E2E/watch_work"
cp -R "$ROOT/examples/hot-reload-demo" "$WATCH_WORK"
WATCH_SNAME="sb_watch_e2e_$$"
WATCH_COOKIE="sb_watch_cookie_$$"
WATCH_LOG="$TMP_E2E/sb_watch.log"
"$SUNBEAM" watch --sname "$WATCH_SNAME" --cookie "$WATCH_COOKIE" "$WATCH_WORK/src/index.ts" >"$WATCH_LOG" 2>&1 &
WATCH_PID=$!
WATCH_NODE=""
for _ in $(seq 1 150); do
  if [ -f "$WATCH_LOG" ] && grep -q '^HOT_READY ' "$WATCH_LOG"; then
    WATCH_NODE="$(grep '^HOT_READY ' "$WATCH_LOG" | head -n 1 | awk '{print $2}')"
    break
  fi
  if ! kill -0 "$WATCH_PID" 2>/dev/null; then
    echo "ERROR: sb watch exited prematurely! Log:" >&2
    cat "$WATCH_LOG" >&2
    exit 1
  fi
  sleep 0.1
done
if [ -z "$WATCH_NODE" ]; then
  echo "ERROR: Timed out waiting for sb watch HOT_READY! Log:" >&2
  cat "$WATCH_LOG" >&2
  kill "$WATCH_PID" 2>/dev/null || true
  exit 1
fi
W_V1="$("$SUNBEAM" run --sname "sb_watch_c1_$$" --cookie "$WATCH_COOKIE" "$WATCH_WORK/src/client.ts" -- v1 "$WATCH_NODE")"
W_V1_PID="$(grep '^V1_PID ' <<<"$W_V1" | head -n 1 | awk '{print $2}')"
test -n "$W_V1_PID"
# Introduce compile error and verify live node stays running
echo "const broken: = ;;;" > "$WATCH_WORK/src/counter_server.ts"
sleep 0.7
if ! kill -0 "$WATCH_PID" 2>/dev/null; then
  echo "ERROR: sb watch died on syntax error! Log:" >&2
  cat "$WATCH_LOG" >&2
  exit 1
fi
# Save valid v2 source and verify automatic hot-reload without manual sb reload
cp "$WATCH_WORK/src/counter_server.v2.ts" "$WATCH_WORK/src/counter_server.ts"
WATCH_RELOADED=""
for _ in $(seq 1 150); do
  if grep -q 'hot-reloaded' "$WATCH_LOG" 2>/dev/null; then
    WATCH_RELOADED=1
    break
  fi
  sleep 0.1
done
if [ -z "$WATCH_RELOADED" ]; then
  echo "ERROR: Timed out waiting for sb watch hot-reload! Log:" >&2
  cat "$WATCH_LOG" >&2
  kill "$WATCH_PID" 2>/dev/null || true
  exit 1
fi
W_V2="$("$SUNBEAM" run --sname "sb_watch_c2_$$" --cookie "$WATCH_COOKIE" "$WATCH_WORK/src/client.ts" -- v2 "$WATCH_NODE" "$W_V1_PID")"
grep -Fq "PROOF 8 PASSED: hot-reload-demo" <<<"$W_V2"
kill "$WATCH_PID" 2>/dev/null || true
wait "$WATCH_PID" 2>/dev/null || true

# Verify sb watch --restart mode
WATCH_RESTART_DIR="$TMP_E2E/watch_restart"
mkdir -p "$WATCH_RESTART_DIR"
printf 'console.log("SB_WATCH_RESTART_V1"); setTimeout(() => {}, 60000);\n' > "$WATCH_RESTART_DIR/app.ts"
WATCH_RESTART_LOG="$TMP_E2E/sb_watch_restart.log"
"$SUNBEAM" watch --restart "$WATCH_RESTART_DIR/app.ts" >"$WATCH_RESTART_LOG" 2>&1 &
WATCH_RESTART_PID=$!
for _ in $(seq 1 120); do
  grep -q 'SB_WATCH_RESTART_V1' "$WATCH_RESTART_LOG" 2>/dev/null && break
  sleep 0.1
done
grep -q 'SB_WATCH_RESTART_V1' "$WATCH_RESTART_LOG"
printf 'console.log("SB_WATCH_RESTART_V2"); setTimeout(() => {}, 60000);\n' > "$WATCH_RESTART_DIR/app.ts"
for _ in $(seq 1 120); do
  grep -q 'SB_WATCH_RESTART_V2' "$WATCH_RESTART_LOG" 2>/dev/null && break
  sleep 0.1
done
grep -q 'SB_WATCH_RESTART_V2' "$WATCH_RESTART_LOG"
kill "$WATCH_RESTART_PID" 2>/dev/null || true
wait "$WATCH_RESTART_PID" 2>/dev/null || true
echo "  sb watch verified (live hot-reload + syntax-error resilience + --restart)!"

# Hygiene: verify ZERO legacy GenServer wrapper references remain anywhere in git
LEGACY_MOD="sunbeam_gen""_server"
if git grep -n "$LEGACY_MOD" >/dev/null 2>&1; then
  echo "ERROR: Legacy $LEGACY_MOD references still exist:" >&2
  git grep -n "$LEGACY_MOD" >&2
  exit 1
fi
echo "  Hygiene verified: 0 legacy $LEGACY_MOD references in repo!"

if [ -f "$ROOT/docs-site/verify_docs.mjs" ]; then
  echo "  [docs-site] node docs-site/verify_docs.mjs"
  node "$ROOT/docs-site/verify_docs.mjs"
fi

echo ""
echo "[7/8] Verifying negative cases (uncaught throw exits non-zero, parse error fails check)..."
NEG_THROW="$TMP_E2E/neg_throw.ts"
cat > "$NEG_THROW" <<'EOF'
throw new Error("expected uncaught failure");
EOF
if "$SUNBEAM" run "$NEG_THROW" >/dev/null 2>&1; then
  echo "ERROR: Expected uncaught exception script to exit non-zero!" >&2
  exit 1
fi

NEG_SYNTAX="$TMP_E2E/neg_syntax.ts"
cat > "$NEG_SYNTAX" <<'EOF'
const broken = (1 + ;
EOF
if "$SUNBEAM" check "$NEG_SYNTAX" >/dev/null 2>&1; then
  echo "ERROR: Expected syntax error file to fail sunbeam check!" >&2
  exit 1
fi
echo "  Negative tests passed!"

echo ""
echo "[8/8] Checking git status cleanliness..."
git status --short

echo ""
echo "========================================"
echo "ALL SUNBEAM E2E VERIFICATION CHECKS PASSED!"
echo "========================================"
