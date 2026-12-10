#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
NODE_BIN="${NODE_BIN:-/home/harry/.local/bin/node}"
SUNBEAM_BIN="${SUNBEAM_BIN:-$ROOT/target/debug/sunbeam}"
TIMEOUT_SECS="${TIMEOUT_SECS:-30}"

MODE="both"
FILTERS=()
for arg in "$@"; do
  case "$arg" in
    --node-only) MODE="node" ;;
    --sunbeam-only) MODE="sunbeam" ;;
    --help|-h)
      echo "Usage: $0 [--node-only|--sunbeam-only] [test-substring...]"
      exit 0
      ;;
    *) FILTERS+=("$arg") ;;
  esac
done

if [ ! -x "$NODE_BIN" ]; then
  echo "ERROR: Node.js binary not found at $NODE_BIN" >&2
  exit 1
fi

if [ "$MODE" != "node" ] && [ ! -x "$SUNBEAM_BIN" ]; then
  echo "ERROR: sunbeam binary not found at $SUNBEAM_BIN (run cargo build --bin sunbeam)" >&2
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

TMP_LOGS="$(mktemp -d "${TMPDIR:-/tmp}/sunbeam-compat-XXXXXX")"
trap 'rm -rf "$TMP_LOGS"' EXIT

NODE_VER="$("$NODE_BIN" --version)"
echo "================================================================"
echo "sunbeam Differential Node.js Compatibility Test Suite"
echo "Node.js : $NODE_BIN ($NODE_VER)"
echo "sunbeam  : $SUNBEAM_BIN"
echo "Tests   : ${#TESTS[@]} files (timeout ${TIMEOUT_SECS}s/file)"
echo "================================================================"

NODE_PASS=0
NODE_FAIL=0
SUNBEAM_PASS=0
SUNBEAM_FAIL=0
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

# Check if `sunbeam test` subcommand exists
HAS_SUNBEAM_TEST=0
if [ "$MODE" != "node" ] && "$SUNBEAM_BIN" test --help >/dev/null 2>&1; then
  HAS_SUNBEAM_TEST=1
fi

printf "%-30s | %-10s | %-10s\n" "Test File" "Node.js" "sunbeam"
printf "%-30s-+-%-10s-+-%-10s\n" "------------------------------" "----------" "----------"

for test_file in "${TESTS[@]}"; do
  base="$(basename "$test_file")"
  node_status="SKIP"
  sunbeam_status="SKIP"
  node_rc=0
  sunbeam_rc=0

  node_log="$TMP_LOGS/${base}.node.log"
  sunbeam_log="$TMP_LOGS/${base}.sunbeam.log"

  if [ "$MODE" != "sunbeam" ]; then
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
    if [[ "$base" == "17-node-test-runner.mjs" ]] && [ "$HAS_SUNBEAM_TEST" -eq 1 ]; then
      run_with_timeout "$sunbeam_log" "$SUNBEAM_BIN" test "$test_file"
    else
      run_with_timeout "$sunbeam_log" "$SUNBEAM_BIN" run "$test_file"
    fi
    sunbeam_rc=$?
    if [ "$sunbeam_rc" -eq 0 ]; then
      sunbeam_status="PASS"
      SUNBEAM_PASS=$((SUNBEAM_PASS + 1))
    elif [ "$sunbeam_rc" -eq 124 ]; then
      sunbeam_status="TIMEOUT"
      SUNBEAM_FAIL=$((SUNBEAM_FAIL + 1))
    else
      sunbeam_status="FAIL($sunbeam_rc)"
      SUNBEAM_FAIL=$((SUNBEAM_FAIL + 1))
    fi
  fi

  if [ "$MODE" = "both" ] && [ "$node_rc" -eq 0 ] && [ "$sunbeam_rc" -eq 0 ]; then
    PARITY_PASS=$((PARITY_PASS + 1))
  fi

  printf "%-30s | %-10s | %-10s\n" "$base" "$node_status" "$sunbeam_status"

  if [ "$MODE" != "sunbeam" ] && [ "$node_rc" -ne 0 ]; then
    FAIL_DETAILS+=("=== NODE BASELINE FAILURE: $base (exit $node_rc) ==="$'\n'"$(tail -n 60 "$node_log")")
  fi
  if [ "$MODE" != "node" ] && [ "$sunbeam_rc" -ne 0 ]; then
    FAIL_DETAILS+=("=== SUNBEAM FAILURE: $base (exit $sunbeam_rc) ==="$'\n'"$(tail -n 80 "$sunbeam_log")")
  fi
done

echo "================================================================"
if [ "$MODE" != "sunbeam" ]; then
  NODE_PCT=$((NODE_PASS * 100 / TOTAL))
  echo "Node.js Baseline Passed: $NODE_PASS / $TOTAL (${NODE_PCT}%)"
fi
if [ "$MODE" != "node" ]; then
  SUNBEAM_PCT=$((SUNBEAM_PASS * 100 / TOTAL))
  echo "sunbeam Passed:           $SUNBEAM_PASS / $TOTAL (${SUNBEAM_PCT}%)"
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
elif [ "$MODE" = "sunbeam" ]; then
  [ "$SUNBEAM_FAIL" -eq 0 ]
else
  [ "$NODE_FAIL" -eq 0 ] && [ "$SUNBEAM_FAIL" -eq 0 ]
fi
