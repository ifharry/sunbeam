#!/usr/bin/env bash
set -euo pipefail

SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SUITE_DIR/../.." && pwd)"

BUN_BIN="${BUN_BIN:-/home/harry/.bun/bin/bun}"
NODE_BIN="${NODE_BIN:-/home/harry/.local/bin/node}"
ERL_BIN="${ERL_BIN:-/home/harry/.local/bin/erl}"
BOMB_BIN="${BOMB_BIN:-$(command -v bombardier 2>/dev/null || echo /home/harry/go/bin/bombardier)}"
BENCH_RUNS="${BENCH_RUNS:-3}"
BOMB_CONNS="${BOMB_CONNS:-50}"
BOMB_DUR="${BOMB_DUR:-5s}"
BUILD_ROOT="${BUN_SUITE_BUILD_DIR:-/tmp/bun-suite-build}"
_NPROC="$(nproc 2>/dev/null || echo 16)"
_IOT=$(( _NPROC / 4 )); (( _IOT < 2 )) && _IOT=2; (( _IOT > 8 )) && _IOT=8
_IOP=$(( _NPROC / 8 )); (( _IOP < 2 )) && _IOP=2; (( _IOP > 4 )) && _IOP=4; (( _IOP > _IOT )) && _IOP=$_IOT
_SDIO=$(( _NPROC * 2 )); (( _SDIO < 32 )) && _SDIO=32; (( _SDIO > 128 )) && _SDIO=128
SUNBEAM_ERL_FLAGS="${SUNBEAM_ERL_FLAGS:-+P 1048576 +IOt $_IOT +IOp $_IOP +SDio $_SDIO}"

if [[ -n "${SUNBEAM_BIN:-}" ]]; then
  SB="$SUNBEAM_BIN"
elif [[ -x "$REPO_ROOT/target/release/sb" ]]; then
  SB="$REPO_ROOT/target/release/sb"
elif [[ -x "$REPO_ROOT/target/release/sunbeam" ]]; then
  SB="$REPO_ROOT/target/release/sunbeam"
elif [[ -x "$REPO_ROOT/target/release/sunbeam" ]]; then
  SB="$REPO_ROOT/target/release/sunbeam"
else
  echo "ERROR: sb/sunbeam release binary not found" >&2
  exit 1
fi

if [[ ! -x "$BOMB_BIN" ]]; then
  echo "ERROR: bombardier not found at $BOMB_BIN (install via: go install github.com/codesenberg/bombardier@latest)" >&2
  exit 1
fi

EXPRESS_DIR="$SUITE_DIR/express-tls"
WS_DIR="$SUITE_DIR/websocket-broadcast"
CERT_FILE="$EXPRESS_DIR/cert.pem"
KEY_FILE="$EXPRESS_DIR/key.pem"

# Ensure npm dependencies and self-signed TLS 1.3 cert exist
if [[ ! -d "$EXPRESS_DIR/node_modules/express" ]]; then
  (cd "$EXPRESS_DIR" && npm install --no-audit --no-fund >/dev/null)
fi
if [[ ! -d "$WS_DIR/node_modules/ws" ]]; then
  (cd "$WS_DIR" && npm install --no-audit --no-fund >/dev/null)
fi
if [[ ! -f "$CERT_FILE" || ! -f "$KEY_FILE" ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$KEY_FILE" -out "$CERT_FILE" -days 365 -subj "/CN=localhost" 2>/dev/null
fi

TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 || "${TARGETS[0]}" == "all" ]]; then
  TARGETS=(raw-http raw-https express express-tls ws-broadcast)
fi

echo "=== sunbeam (sb) vs Bun 1.4.4 vs Node.js 24.22 — Official Bun Bench Suite ==="
echo "Bun:        $($BUN_BIN --version)"
echo "Node:       $($NODE_BIN --version)"
echo "BEAM:       $($ERL_BIN -noshell -eval 'io:format("OTP ~s schedulers=~p jit=~p", [erlang:system_info(otp_release), erlang:system_info(schedulers), erlang:system_info(emu_flavor)]), halt().')"
echo "sunbeam:    $SB ($("$SB" --version 2>/dev/null || echo unknown))"
echo "bombardier: $BOMB_BIN (-c $BOMB_CONNS -d $BOMB_DUR)"
echo "Runs:       $BENCH_RUNS (median)"
echo ""

# Pre-build sunbeam targets once
mkdir -p "$BUILD_ROOT"
RT_DIR="$BUILD_ROOT/_rt"
RT_BUILT=0

build_sb_target() {
  local name="$1" entry="$2"
  local out="$BUILD_ROOT/$name"
  mkdir -p "$out"
  if [[ "$RT_BUILT" -eq 0 ]]; then
    "$SB" build "$entry" -o "$out" >/dev/null
    rm -rf "$RT_DIR"
    cp -a "$out/rt" "$RT_DIR"
    RT_BUILT=1
  else
    "$SB" build "$entry" -o "$out" --no-runtime >/dev/null
  fi
}

echo "Pre-building sunbeam server targets..."
for t in "${TARGETS[@]}"; do
  case "$t" in
    raw-http)     build_sb_target raw-http "$EXPRESS_DIR/raw-http.mjs" ;;
    raw-https)    build_sb_target raw-https "$EXPRESS_DIR/raw-https.mjs" ;;
    express)      build_sb_target express "$EXPRESS_DIR/express.mjs" ;;
    express-tls)  build_sb_target express-tls "$EXPRESS_DIR/express-tls.mjs" ;;
    ws-broadcast) build_sb_target ws-broadcast "$WS_DIR/chat-server.node.mjs" ;;
    *) echo "Unknown target: $t" >&2; exit 1 ;;
  esac
done
echo "Build complete."
echo ""

get_mod_atom() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["entry_module"])' "$BUILD_ROOT/$1/sunbeam-manifest.json"
}

wait_for_http() {
  local url="$1" pid="$2"
  for _ in $(seq 1 60); do
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    if curl -sk --max-time 1 "$url" | grep -q "Hello World!"; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

# Benchmark an HTTP/HTTPS server on one runtime -> outputs "OK|med_rps|med_p99_ms" or "FAIL|ERR|ERR|reason"
bench_http_runtime() {
  local rt="$1" name="$2" script="$3" proto="$4" port="$5"
  local url="${proto}://127.0.0.1:${port}/"
  local log="/tmp/bun_suite_${name}_${rt}.log"
  local pid=""

  case "$rt" in
    bun)
      PORT="$port" TLS_CERT="$CERT_FILE" TLS_KEY="$KEY_FILE" \
        "$BUN_BIN" run "$script" >"$log" 2>&1 &
      pid=$!
      ;;
    node)
      PORT="$port" TLS_CERT="$CERT_FILE" TLS_KEY="$KEY_FILE" \
        "$NODE_BIN" "$script" >"$log" 2>&1 &
      pid=$!
      ;;
    sunbeam)
      local mod
      mod="$(get_mod_atom "$name")"
      # shellcheck disable=SC2206
      local erl_extra=( $SUNBEAM_ERL_FLAGS )
      PORT="$port" TLS_CERT="$CERT_FILE" TLS_KEY="$KEY_FILE" \
        "$ERL_BIN" -noshell "${erl_extra[@]}" -pa "$BUILD_ROOT/$name" -pa "$RT_DIR" \
        -eval "sunbeam_rt:run_entry('${mod}')" >"$log" 2>&1 &
      pid=$!
      ;;
  esac

  if ! wait_for_http "$url" "$pid"; then
    local reason
    reason="$(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ' || true)"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    echo "FAIL|ERR|ERR|startup/verify failed: $reason"
    return 0
  fi

  # Short warmup (1s) so JIT/TLS caches warm cleanly
  "$BOMB_BIN" -k -c "$BOMB_CONNS" -d 1s -H "Accept-Encoding: identity" --print=r --format=json "$url" >/dev/null 2>&1 || true

  local -a rps_vals=()
  local -a p99_vals=()
  for ((r = 1; r <= BENCH_RUNS; r++)); do
    local jout
    set +e
    jout="$("$BOMB_BIN" -k -c "$BOMB_CONNS" -d "$BOMB_DUR" -l -H "Accept-Encoding: identity" --print=r --format=json "$url" 2>/dev/null)"
    local rc=$?
    set -e
    if [[ $rc -ne 0 || -z "$jout" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      echo "FAIL|ERR|ERR|bombardier rc=$rc"
      return 0
    fi
    local parsed
    parsed="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])["result"]
ok2xx = d.get("req2xx", 0)
bad = d.get("req1xx",0)+d.get("req3xx",0)+d.get("req4xx",0)+d.get("req5xx",0)+d.get("others",0)
rps = d["rps"]["mean"]
p99_ms = d["latency"]["percentiles"]["99"] / 1000.0
if ok2xx == 0 or bad > ok2xx * 0.01:
    print(f"BAD|{ok2xx}|{bad}")
else:
    print(f"OK|{rps:.1f}|{p99_ms:.2f}")
' "$jout")"
    IFS='|' read -r pst prps pp99 <<< "$parsed"
    if [[ "$pst" != "OK" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      echo "FAIL|ERR|ERR|non-2xx responses: $parsed"
      return 0
    fi
    rps_vals+=("$prps")
    p99_vals+=("$pp99")
  done

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  local med_rps med_p99
  med_rps="$(python3 -c 'import statistics,sys; print(f"{statistics.median(float(x) for x in sys.argv[1:]):.1f}")' "${rps_vals[@]}")"
  med_p99="$(python3 -c 'import statistics,sys; print(f"{statistics.median(float(x) for x in sys.argv[1:]):.2f}")' "${p99_vals[@]}")"
  echo "OK|$med_rps|$med_p99"
}

# Benchmark WebSocket 32-client broadcast (4 x 8 Bun client processes) -> "OK|med_msgs_per_sec|-"
bench_ws_runtime() {
  local rt="$1" port="$2"
  local script="$WS_DIR/chat-server.node.mjs"
  local client_script="$WS_DIR/chat-client.mjs"
  local log="/tmp/bun_suite_ws_${rt}.log"
  local pid=""

  case "$rt" in
    bun)
      PORT="$port" CLIENTS_COUNT=32 "$BUN_BIN" run "$script" >"$log" 2>&1 &
      pid=$!
      ;;
    node)
      PORT="$port" CLIENTS_COUNT=32 "$NODE_BIN" "$script" >"$log" 2>&1 &
      pid=$!
      ;;
    sunbeam)
      local mod
      mod="$(get_mod_atom ws-broadcast)"
      # shellcheck disable=SC2206
      local erl_extra=( $SUNBEAM_ERL_FLAGS )
      PORT="$port" CLIENTS_COUNT=32 "$ERL_BIN" -noshell "${erl_extra[@]}" \
        -pa "$BUILD_ROOT/ws-broadcast" -pa "$RT_DIR" \
        -eval "sunbeam_rt:run_entry('${mod}')" >"$log" 2>&1 &
      pid=$!
      ;;
  esac

  # Wait until server prints Waiting
  local ready=0
  for _ in $(seq 1 50); do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    if grep -q "Waiting for" "$log" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
  done
  if [[ "$ready" -ne 1 ]]; then
    local reason
    reason="$(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ' || true)"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    echo "FAIL|ERR|ERR|server failed to start: $reason"
    return 0
  fi

  # Launch 4 client processes x 8 clients = 32 total closed-loop clients (exact Bun README setup)
  local -a cpids=()
  for c in 1 2 3 4; do
    SERVER="ws://127.0.0.1:${port}" CLIENTS_COUNT=8 TOTAL_CLIENTS=32 \
      timeout -k 2s 18s "$BUN_BIN" run "$client_script" >"/tmp/bun_suite_ws_client_${rt}_${c}.log" 2>&1 &
    cpids+=($!)
  done

  local all_ok=1
  for cpid in "${cpids[@]}"; do
    if ! wait "$cpid"; then
      all_ok=0
    fi
  done

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true

  if [[ "$all_ok" -ne 1 ]]; then
    local cerr
    cerr="$(tail -n 3 "/tmp/bun_suite_ws_client_${rt}_1.log" 2>/dev/null | tr '\n' ' ' || true)"
    echo "FAIL|ERR|ERR|client failed: $cerr"
    return 0
  fi

  local med_mps
  med_mps="$(python3 -c '
import re, statistics, sys
rt = sys.argv[1]
per_sec = []
for c in range(1, 5):
    txt = open(f"/tmp/bun_suite_ws_client_{rt}_{c}.log").read()
    nums = [int(m.group(1)) for m in re.finditer(r"^(\d+) messages per second", txt, re.M)]
    if len(nums) < 5:
        print("ERR")
        sys.exit(0)
    per_sec.append(nums)
# Sum across all 4 client processes for each steady-state second (skip second 0 warmup)
min_len = min(len(x) for x in per_sec)
totals = [sum(per_sec[c][s] for c in range(4)) for s in range(1, min_len)]
print(f"{statistics.median(totals):.1f}")
' "$rt")"

  if [[ "$med_mps" == "ERR" || -z "$med_mps" ]]; then
    echo "FAIL|ERR|ERR|insufficient ws client samples"
    return 0
  fi
  echo "OK|$med_mps|-"
}

printf "| %-18s | %14s | %14s | %14s | %14s | %14s | %-16s |\n" \
  "Benchmark" "Bun (ops/s)" "Node (ops/s)" "sunbeam (ops/s)" "vs Bun" "vs Node" "Status"
printf "|-%-18s-|-%14s-|-%14s-|-%14s-|-%14s-|-%14s-|-%-16s-|\n" \
  "------------------" "--------------" "--------------" "--------------" "--------------" "--------------" "----------------"

PORT_BASE=14100
FAILURES=0
declare -a NOTES=()

for t in "${TARGETS[@]}"; do
  p_bun=$((PORT_BASE++))
  p_node=$((PORT_BASE++))
  p_sb=$((PORT_BASE++))

  case "$t" in
    raw-http)
      bun_r="$(bench_http_runtime bun raw-http "$EXPRESS_DIR/raw-http.mjs" http "$p_bun")"
      node_r="$(bench_http_runtime node raw-http "$EXPRESS_DIR/raw-http.mjs" http "$p_node")"
      sb_r="$(bench_http_runtime sunbeam raw-http "$EXPRESS_DIR/raw-http.mjs" http "$p_sb")"
      ;;
    raw-https)
      bun_r="$(bench_http_runtime bun raw-https "$EXPRESS_DIR/raw-https.mjs" https "$p_bun")"
      node_r="$(bench_http_runtime node raw-https "$EXPRESS_DIR/raw-https.mjs" https "$p_node")"
      sb_r="$(bench_http_runtime sunbeam raw-https "$EXPRESS_DIR/raw-https.mjs" https "$p_sb")"
      ;;
    express)
      bun_r="$(bench_http_runtime bun express "$EXPRESS_DIR/express.mjs" http "$p_bun")"
      node_r="$(bench_http_runtime node express "$EXPRESS_DIR/express.mjs" http "$p_node")"
      sb_r="$(bench_http_runtime sunbeam express "$EXPRESS_DIR/express.mjs" http "$p_sb")"
      ;;
    express-tls)
      bun_r="$(bench_http_runtime bun express-tls "$EXPRESS_DIR/express-tls.mjs" https "$p_bun")"
      node_r="$(bench_http_runtime node express-tls "$EXPRESS_DIR/express-tls.mjs" https "$p_node")"
      sb_r="$(bench_http_runtime sunbeam express-tls "$EXPRESS_DIR/express-tls.mjs" https "$p_sb")"
      ;;
    ws-broadcast)
      bun_r="$(bench_ws_runtime bun "$p_bun")"
      node_r="$(bench_ws_runtime node "$p_node")"
      sb_r="$(bench_ws_runtime sunbeam "$p_sb")"
      ;;
  esac

  IFS='|' read -r bs bv bp berr <<< "$bun_r"
  IFS='|' read -r ns nv np nerr <<< "$node_r"
  IFS='|' read -r ss sv sp serr <<< "$sb_r"

  vs_bun="N/A"
  vs_node="N/A"
  status="OK"
  if [[ "$bs" != "OK" || "$ns" != "OK" || "$ss" != "OK" ]]; then
    FAILURES=$((FAILURES + 1))
    status="PARTIAL/FAIL"
    NOTES+=("[$t] bun=($bun_r) node=($node_r) sunbeam=($sb_r)")
  else
    vs_bun="$(python3 -c "print(f'{float(\"$sv\")/float(\"$bv\"):.2f}x')")"
    vs_node="$(python3 -c "print(f'{float(\"$sv\")/float(\"$nv\"):.2f}x')")"
    if [[ "$sp" != "-" ]]; then
      NOTES+=("[$t] p99 latency: Bun=${bp}ms | Node=${np}ms | sunbeam=${sp}ms")
    fi
  fi

  printf "| %-18s | %14s | %14s | %14s | %14s | %14s | %-16s |\n" \
    "$t" "$bv" "$nv" "$sv" "$vs_bun" "$vs_node" "$status"
done

if [[ ${#NOTES[@]} -gt 0 ]]; then
  echo ""
  echo "=== DETAILS / LATENCY ==="
  for n in "${NOTES[@]}"; do
    echo "  $n"
  done
fi

exit "$FAILURES"
