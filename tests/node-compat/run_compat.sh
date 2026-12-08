#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
NODE_BIN="${NODE_BIN:-/home/harry/.local/bin/node}"
TSBEAM_BIN="${TSBEAM_BIN:-$ROOT/target/debug/tsbeam}"
TIMEOUT_SECS="${TIMEOUT_SECS:-30}"

MODE="both"
FILTERS=()
for arg in "$@"; do
  case "$arg" in
    --node-only) MODE="node" ;;
    --tsbeam-only) MODE="tsbeam" ;;
    --help|-h)
      echo "Usage: $0 [--node-only|--tsbeam-only] [test-substring...]"
      exit 0
      ;;
    *) FILTERS+=("$arg") ;;
  esac
done

if [ ! -x "$NODE_BIN" ]; then
  echo "ERROR: Node.js binary not found at $NODE_BIN" >&2
  exit 1
fi

if [ "$MODE" != "node" ] && [ ! -x "$TSBEAM_BIN" ]; then
  echo "ERROR: tsbeam binary not found at $TSBEAM_BIN (run cargo build --bin tsbeam)" >&2
  exit 1
fi

mapfile -t ALL_TESTS < <(
  find "$SCRIPT_DIR" -maxdepth 1 -type f \( -name '[0-9][0-9]-*.mjs' -o -name '[0-9][0-9]-*.cjs' -o -name '[0-9][0-9]-*.js' \) | sort
)

TESTS=()
for t in "${ALL_TESTS[@]}"; do
  base="$(basename "$t")"
  if [ "${#FILTERS[@]}" -eq 0 ]; then
    TESTS+=("$t")
  else
    matched=0
    for f in "${FILTERS[@]}"; do
      if [[ "$base" == *"$f"* ]]; then
        matched=1
        break
      fi
    done
    if [ "$matched" -eq 1 ]; then
      TESTS+=("$t")
    fi
  fi
done

if [ "${#TESTS[@]}" -eq 0 ]; then
  echo "ERROR: No matching test files found in $SCRIPT_DIR" >&2
  exit 1
fi

TMP_LOGS="$(mktemp -d "${TMPDIR:-/tmp}/tsbeam-compat-XXXXXX")"
trap 'rm -rf "$TMP_LOGS"' EXIT

NODE_VER="$("$NODE_BIN" --version)"
echo "================================================================"
echo "tsbeam Differential Node.js Compatibility Test Suite"
echo "Node.js : $NODE_BIN ($NODE_VER)"
echo "tsbeam  : $TSBEAM_BIN"
echo "Tests   : ${#TESTS[@]} files (timeout ${TIMEOUT_SECS}s/file)"
echo "================================================================"

NODE_PASS=0
NODE_FAIL=0
TSBEAM_PASS=0
TSBEAM_FAIL=0
PARITY_PASS=0
TOTAL="${#TESTS[@]}"

FAIL_DETAILS=()

run_with_timeout() {
  local log_file="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=5 "$TIMEOUT_SECS" "$@" >"$log_file" 2>&1
    return $?
  else
    "$@" >"$log_file" 2>&1
    return $?
  fi
}

# Check if `tsbeam test` subcommand exists
HAS_TSBEAM_TEST=0
if [ "$MODE" != "node" ] && "$TSBEAM_BIN" test --help >/dev/null 2>&1; then
  HAS_TSBEAM_TEST=1
fi

printf "%-30s | %-10s | %-10s\n" "Test File" "Node.js" "tsbeam"
printf "%-30s-+-%-10s-+-%-10s\n" "------------------------------" "----------" "----------"

for test_file in "${TESTS[@]}"; do
  base="$(basename "$test_file")"
  node_status="SKIP"
  tsbeam_status="SKIP"
  node_rc=0
  tsbeam_rc=0

  node_log="$TMP_LOGS/${base}.node.log"
  tsbeam_log="$TMP_LOGS/${base}.tsbeam.log"

  if [ "$MODE" != "tsbeam" ]; then
    run_with_timeout "$node_log" "$NODE_BIN" "$test_file"
    node_rc=$?
    if [ "$node_rc" -eq 0 ]; then
      node_status="PASS"
      NODE_PASS=$((NODE_PASS + 1))
    elif [ "$node_rc" -eq 124 ]; then
      node_status="TIMEOUT"
      NODE_FAIL=$((NODE_FAIL + 1))
    else
      node_status="FAIL($node_rc)"
      NODE_FAIL=$((NODE_FAIL + 1))
    fi
  fi

  if [ "$MODE" != "node" ]; then
    if [[ "$base" == "17-node-test-runner.mjs" ]] && [ "$HAS_TSBEAM_TEST" -eq 1 ]; then
      run_with_timeout "$tsbeam_log" "$TSBEAM_BIN" test "$test_file"
    else
      run_with_timeout "$tsbeam_log" "$TSBEAM_BIN" run "$test_file"
    fi
    tsbeam_rc=$?
    if [ "$tsbeam_rc" -eq 0 ]; then
      tsbeam_status="PASS"
      TSBEAM_PASS=$((TSBEAM_PASS + 1))
    elif [ "$tsbeam_rc" -eq 124 ]; then
      tsbeam_status="TIMEOUT"
      TSBEAM_FAIL=$((TSBEAM_FAIL + 1))
    else
      tsbeam_status="FAIL($tsbeam_rc)"
      TSBEAM_FAIL=$((TSBEAM_FAIL + 1))
    fi
  fi

  if [ "$MODE" = "both" ] && [ "$node_rc" -eq 0 ] && [ "$tsbeam_rc" -eq 0 ]; then
    PARITY_PASS=$((PARITY_PASS + 1))
  fi

  printf "%-30s | %-10s | %-10s\n" "$base" "$node_status" "$tsbeam_status"

  if [ "$MODE" != "tsbeam" ] && [ "$node_rc" -ne 0 ]; then
    FAIL_DETAILS+=("=== NODE BASELINE FAILURE: $base (exit $node_rc) ==="$'\n'"$(tail -n 60 "$node_log")")
  fi
  if [ "$MODE" != "node" ] && [ "$tsbeam_rc" -ne 0 ]; then
    FAIL_DETAILS+=("=== TSBEAM FAILURE: $base (exit $tsbeam_rc) ==="$'\n'"$(tail -n 80 "$tsbeam_log")")
  fi
done

echo "================================================================"
if [ "$MODE" != "tsbeam" ]; then
  NODE_PCT=$((NODE_PASS * 100 / TOTAL))
  echo "Node.js Baseline Passed: $NODE_PASS / $TOTAL (${NODE_PCT}%)"
fi
if [ "$MODE" != "node" ]; then
  TSBEAM_PCT=$((TSBEAM_PASS * 100 / TOTAL))
  echo "tsbeam Passed:           $TSBEAM_PASS / $TOTAL (${TSBEAM_PCT}%)"
fi
if [ "$MODE" = "both" ]; then
  PARITY_PCT=$((PARITY_PASS * 100 / TOTAL))
  echo "Differential Parity:     $PARITY_PASS / $TOTAL (${PARITY_PCT}%)"
fi
echo "================================================================"

if [ "${#FAIL_DETAILS[@]}" -gt 0 ]; then
  echo ""
  echo "FAILURE DIAGNOSTICS:"
  for detail in "${FAIL_DETAILS[@]}"; do
    echo ""
    echo "$detail"
  done
fi

if [ "$MODE" = "node" ]; then
  [ "$NODE_FAIL" -eq 0 ]
elif [ "$MODE" = "tsbeam" ]; then
  [ "$TSBEAM_FAIL" -eq 0 ]
else
  [ "$NODE_FAIL" -eq 0 ] && [ "$TSBEAM_FAIL" -eq 0 ]
fi
