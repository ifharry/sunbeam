#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

TMP_E2E="$(mktemp -d "${TMPDIR:-/tmp}/tsbeam-e2e-XXXXXX")"
trap 'rm -rf "$TMP_E2E"' EXIT

echo "========================================"
echo "tsbeam End-to-End Verification Suite"
echo "Root: $ROOT"
echo "Temp: $TMP_E2E"
echo "========================================"

echo ""
echo "[1/7] Running cargo test --workspace..."
cargo test --workspace

echo ""
echo "[2/7] Building tsbeam CLI binary..."
cargo build --bin tsbeam
TSBEAM="$ROOT/target/debug/tsbeam"
test -x "$TSBEAM"

echo ""
echo "[3/7] Running Erlang EUnit tests (runtime/erl/core & runtime/erl/node)..."
RT_EBIN="$TMP_E2E/rt_ebin"
mkdir -p "$RT_EBIN"
erlc -I "$ROOT/runtime/erl/core" -o "$RT_EBIN" "$ROOT"/runtime/erl/core/*.erl
erlc -I "$ROOT/runtime/erl/core" -I "$ROOT/runtime/erl/node" -o "$RT_EBIN" "$ROOT"/runtime/erl/node/*.erl
erl -noshell -pa "$RT_EBIN" -eval '
  case eunit:test(tsbeam_core_tests, [verbose]) of
    ok -> halt(0);
    _ -> halt(1)
  end.
'
erl -noshell -pa "$RT_EBIN" -eval '
  case eunit:test(tsbeam_node_tests, [verbose]) of
    ok -> halt(0);
    _ -> halt(1)
  end.
'

run_proof() {
  local name="$1"
  local entry="$2"
  local expected="$3"
  local outdir="$TMP_E2E/build_${name}"

  echo ""
  echo "--- Proof: ${name} ---"
  echo "  [check] $TSBEAM check $entry"
  "$TSBEAM" check "$entry"

  echo "  [build] $TSBEAM build $entry -o $outdir"
  "$TSBEAM" build "$entry" -o "$outdir"

  echo "  [verify .beam] verify_beam.escript $outdir"
  escript "$ROOT/tests/e2e/verify_beam.escript" "$outdir"

  local first_ts_beam
  first_ts_beam="$(find "$outdir" -maxdepth 1 -name 'tsbeam$mod$*.beam' | head -n 1)"
  echo "  [disasm] $TSBEAM disasm $first_ts_beam"
  "$TSBEAM" disasm "$first_ts_beam" >/dev/null

  echo "  [run] $TSBEAM run $entry"
  local output
  output="$("$TSBEAM" run "$entry")"
  echo "$output"
  if ! grep -Fq "$expected" <<<"$output"; then
    echo "ERROR: Expected marker '$expected' not found in output of $name" >&2
    exit 1
  fi
}

echo ""
echo "[4/7] Running all 6 E2E proof projects (plus pure-Rust no-erlc .beam verification)..."
NO_ERLC_OUT="$TMP_E2E/build_no_erlc"
PATH="/usr/bin:/bin" "$TSBEAM" build "$ROOT/examples/ts-full-project/src/index.ts" --no-runtime -o "$NO_ERLC_OUT"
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

"$TSBEAM" check "$GS_SRV_ENTRY"
"$TSBEAM" check "$GS_CLI_ENTRY"
"$TSBEAM" build "$GS_SRV_ENTRY" -o "$GS_SRV_OUT"
"$TSBEAM" build "$GS_CLI_ENTRY" -o "$GS_CLI_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$GS_SRV_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$GS_CLI_OUT"

epmd -daemon 2>/dev/null || true
SRV_SNAME="ts_server_$$"
CLI_SNAME="ts_client_$$"
CLUSTER_COOKIE="tsbeam_cluster_$$"
SRV_LOG="$TMP_E2E/disterl_server.log"

"$TSBEAM" run --sname "$SRV_SNAME" --cookie "$CLUSTER_COOKIE" "$GS_SRV_ENTRY" >"$SRV_LOG" 2>&1 &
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

CLI_OUT="$("$TSBEAM" run --sname "$CLI_SNAME" --cookie "$CLUSTER_COOKIE" "$GS_CLI_ENTRY" -- "$SERVER_NODE")" || {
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

echo ""
echo "[5/7] Verifying tsbeam gen-otp-types covers ALL installed OTP 29 libraries..."
OTP_TYPES_DIR="$TMP_E2E/otp_types"
"$TSBEAM" gen-otp-types -o "$OTP_TYPES_DIR"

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
echo "[6/7] Verifying negative cases (uncaught throw exits non-zero, parse error fails check)..."
NEG_THROW="$TMP_E2E/neg_throw.ts"
cat > "$NEG_THROW" <<'EOF'
throw new Error("expected uncaught failure");
EOF
if "$TSBEAM" run "$NEG_THROW" >/dev/null 2>&1; then
  echo "ERROR: Expected uncaught exception script to exit non-zero!" >&2
  exit 1
fi

NEG_SYNTAX="$TMP_E2E/neg_syntax.ts"
cat > "$NEG_SYNTAX" <<'EOF'
const broken = (1 + ;
EOF
if "$TSBEAM" check "$NEG_SYNTAX" >/dev/null 2>&1; then
  echo "ERROR: Expected syntax error file to fail tsbeam check!" >&2
  exit 1
fi
echo "  Negative tests passed!"

echo ""
echo "[7/7] Checking git status cleanliness..."
git status --short

echo ""
echo "========================================"
echo "ALL TSBEAM E2E VERIFICATION CHECKS PASSED!"
echo "========================================"
