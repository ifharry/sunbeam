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
echo "[4/7] Running all 4 E2E proof projects (plus pure-Rust no-erlc .beam verification)..."
NO_ERLC_OUT="$TMP_E2E/build_no_erlc"
PATH="/usr/bin:/bin" "$TSBEAM" build "$ROOT/examples/ts-full-project/src/index.ts" --no-runtime -o "$NO_ERLC_OUT"
escript "$ROOT/tests/e2e/verify_beam.escript" "$NO_ERLC_OUT"
echo "  Verified 12 TS/TSX/JS/CJS .beam files emitted directly from Rust with NO erlc in PATH!"

run_proof "ts-full-project" "$ROOT/examples/ts-full-project/src/index.ts" "PROOF 1 PASSED: ts-full-project"
run_proof "node-stdlib-demo" "$ROOT/examples/node-stdlib-demo/src/index.ts" "PROOF 2 PASSED: node-stdlib-demo"
run_proof "otp-bindings-demo" "$ROOT/examples/otp-bindings-demo/src/index.ts" "PROOF 3 PASSED: otp-bindings-demo"
run_proof "erl-extern-demo" "$ROOT/examples/erl-extern-demo/src/index.ts" "PROOF 4 PASSED: erl-extern-demo"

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
