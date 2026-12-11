#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BUN_BIN="${BUN_BIN:-/home/harry/.bun/bin/bun}"
NODE_BIN="${NODE_BIN:-/home/harry/.local/bin/node}"
ERL_BIN="${ERL_BIN:-/home/harry/.local/bin/erl}"
BENCH_RUNS="${BENCH_RUNS:-1}"
BENCH_TIMEOUT="${BENCH_TIMEOUT:-120}"
BUILD_ROOT="${BENCH_BUILD_DIR:-/tmp/sunbeam-bench-build}"
_NPROC="$(nproc 2>/dev/null || echo 16)"
_IOT=$(( _NPROC / 4 )); (( _IOT < 2 )) && _IOT=2; (( _IOT > 8 )) && _IOT=8
_IOP=$(( _NPROC / 8 )); (( _IOP < 2 )) && _IOP=2; (( _IOP > 4 )) && _IOP=4; (( _IOP > _IOT )) && _IOP=$_IOT
_SDIO=$(( _NPROC * 2 )); (( _SDIO < 32 )) && _SDIO=32; (( _SDIO > 128 )) && _SDIO=128
SUNBEAM_ERL_FLAGS="${SUNBEAM_ERL_FLAGS:-+P 1048576 +IOt $_IOT +IOp $_IOP +SDio $_SDIO}"

if [[ -n "${SUNBEAM_BIN:-}" ]]; then
  SUNBEAM="$SUNBEAM_BIN"
elif [[ -n "${SUNBEAM_BIN:-}" ]]; then
  SUNBEAM="$SUNBEAM_BIN"
elif [[ -x "$REPO_ROOT/target/release/sb" ]]; then
  SUNBEAM="$REPO_ROOT/target/release/sb"
elif [[ -x "$REPO_ROOT/target/release/sunbeam" ]]; then
  SUNBEAM="$REPO_ROOT/target/release/sunbeam"
elif [[ -x "$REPO_ROOT/target/release/sunbeam" ]]; then
  SUNBEAM="$REPO_ROOT/target/release/sunbeam"
elif [[ -x "$REPO_ROOT/target/debug/sb" ]]; then
  SUNBEAM="$REPO_ROOT/target/debug/sb"
elif [[ -x "$REPO_ROOT/target/debug/sunbeam" ]]; then
  SUNBEAM="$REPO_ROOT/target/debug/sunbeam"
else
  echo "ERROR: sb/sunbeam/sunbeam binary not found in target/release or target/debug" >&2
  exit 1
fi

mkdir -p "$BUILD_ROOT"

# Discover benchmarks
declare -a BENCHES=()
if [[ $# -gt 0 ]]; then
  for arg in "$@"; do
    if [[ -f "$arg" ]]; then
      BENCHES+=("$(cd "$(dirname "$arg")" && pwd)/$(basename "$arg")")
    elif [[ -f "$SCRIPT_DIR/$arg" ]]; then
      BENCHES+=("$SCRIPT_DIR/$arg")
    else
      echo "ERROR: benchmark not found: $arg" >&2
      exit 1
    fi
  done
else
  while IFS= read -r f; do
    BENCHES+=("$f")
  done < <(find "$SCRIPT_DIR" -maxdepth 1 -name '[0-9][0-9]-*.mjs' | sort)
fi

if [[ ${#BENCHES[@]} -eq 0 ]]; then
  echo "ERROR: no benchmark scripts found" >&2
  exit 1
fi

echo "=== sunbeam (sb) vs Bun vs Node.js Honest Stdlib Benchmark Suite ==="
echo "Bun:     $($BUN_BIN --version)"
echo "Node:    $($NODE_BIN --version)"
echo "BEAM:    $($ERL_BIN -noshell -eval 'io:format("OTP ~s schedulers=~p jit=~p", [erlang:system_info(otp_release), erlang:system_info(schedulers), erlang:system_info(emu_flavor)]), halt().')"
echo "sunbeam: $SUNBEAM ($("$SUNBEAM" --version 2>/dev/null || echo unknown))"
echo "Runs:    $BENCH_RUNS (median)"
[[ -n "$SUNBEAM_ERL_FLAGS" ]] && echo "ErlFlags: $SUNBEAM_ERL_FLAGS"
echo ""

# Pre-build all selected benchmarks once (compilation excluded from runtime timings)
RT_DIR="$BUILD_ROOT/_rt"
mkdir -p "$RT_DIR"
RT_BUILT=0

declare -A BENCH_DIR_MAP=()
declare -A BENCH_MOD_MAP=()

echo "Pre-building ${#BENCHES[@]} benchmark(s) to .beam..."
for bench in "${BENCHES[@]}"; do
  base="$(basename "$bench" .mjs)"
  out_dir="$BUILD_ROOT/$base"
  mkdir -p "$out_dir"
  if [[ "$RT_BUILT" -eq 0 ]]; then
    "$SUNBEAM" build "$bench" -o "$out_dir" >/dev/null
    # Sync runtime dir into shared _rt (and keep out_dir/rt)
    rm -rf "$RT_DIR"
    cp -a "$out_dir/rt" "$RT_DIR"
    RT_BUILT=1
  else
    "$SUNBEAM" build "$bench" -o "$out_dir" --no-runtime >/dev/null
  fi
  mod_atom="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["entry_module"])' "$out_dir/sunbeam-manifest.json")"
  BENCH_DIR_MAP["$bench"]="$out_dir"
  BENCH_MOD_MAP["$bench"]="$mod_atom"
done
echo "Build complete."
echo ""

# Extra NIF path if built in runtime/nif and not yet bundled into _rt
EXTRA_PA=()
if [[ ! -f "$RT_DIR/sunbeam_nif.beam" && -f "$REPO_ROOT/runtime/nif/sunbeam_nif.beam" ]]; then
  EXTRA_PA+=("-pa" "$REPO_ROOT/runtime/nif")
fi

# Run a command BENCH_RUNS times and output: status|checksum|median_elapsed_ms|median_wall_ms|ops_per_sec
run_timed() {
  local runtime="$1"
  shift
  local -a elapsed_vals=()
  local -a wall_vals=()
  local -a ops_vals=()
  local -a p95_vals=()
  local -a pmax_vals=()
  local checksum=""
  local last_err=""

  for ((r = 1; r <= BENCH_RUNS; r++)); do
    local t_start t_end wall_ms out rc
    t_start="$(date +%s%N)"
    set +e
    out="$(timeout -k 2s "${BENCH_TIMEOUT}s" "$@" 2>&1)"
    rc=$?
    set -e
    t_end="$(date +%s%N)"
    wall_ms="$(python3 -c "print(f'{($t_end - $t_start) / 1e6:.2f}')")"

    if [[ $rc -ne 0 ]]; then
      last_err="rc=$rc: $(echo "$out" | tail -n 3 | tr '\n' ' ')"
      echo "FAIL|ERR|ERR|ERR|$last_err"
      return 0
    fi

    local ok_line
    ok_line="$(echo "$out" | grep -E '^OK checksum=' | tail -n 1 || true)"
    if [[ -z "$ok_line" ]]; then
      last_err="missing OK line: $(echo "$out" | tail -n 2 | tr '\n' ' ')"
      echo "FAIL|ERR|ERR|ERR|$last_err"
      return 0
    fi

    local csum ems ops_sec p95 pmax
    csum="$(echo "$ok_line" | sed -n 's/.*checksum=\([^ ]*\).*/\1/p')"
    ems="$(echo "$ok_line" | sed -n 's/.*elapsed_ms=\([^ ]*\).*/\1/p')"
    ops_sec="$(echo "$ok_line" | sed -n 's/.*ops_per_sec=\([^ ]*\).*/\1/p')"
    p95="$(echo "$ok_line" | sed -n 's/.*ping_p95_ms=\([^ ]*\).*/\1/p')"
    pmax="$(echo "$ok_line" | sed -n 's/.*ping_max_ms=\([^ ]*\).*/\1/p')"

    if [[ -z "$checksum" ]]; then
      checksum="$csum"
    elif [[ "$checksum" != "$csum" ]]; then
      echo "FAIL|NONDET|ERR|ERR|checksum varied: $checksum vs $csum"
      return 0
    fi

    elapsed_vals+=("$ems")
    wall_vals+=("$wall_ms")
    ops_vals+=("$ops_sec")
    [[ -n "$p95" ]] && p95_vals+=("$p95")
    [[ -n "$pmax" ]] && pmax_vals+=("$pmax")
  done

  local med_elapsed med_wall med_ops extra_note=""
  med_elapsed="$(python3 -c 'import statistics,sys; print(f"{statistics.median(float(x) for x in sys.argv[1:]):.2f}")' "${elapsed_vals[@]}")"
  med_wall="$(python3 -c 'import statistics,sys; print(f"{statistics.median(float(x) for x in sys.argv[1:]):.2f}")' "${wall_vals[@]}")"
  med_ops="$(python3 -c 'import statistics,sys; print(int(statistics.median(float(x) for x in sys.argv[1:])))' "${ops_vals[@]}")"
  if [[ ${#p95_vals[@]} -gt 0 && ${#pmax_vals[@]} -gt 0 ]]; then
    local med_p95 med_pmax
    med_p95="$(python3 -c 'import statistics,sys; print(f"{statistics.median(float(x) for x in sys.argv[1:]):.2f}")' "${p95_vals[@]}")"
    med_pmax="$(python3 -c 'import statistics,sys; print(f"{statistics.median(float(x) for x in sys.argv[1:]):.2f}")' "${pmax_vals[@]}")"
    extra_note="p95=${med_p95}ms max=${med_pmax}ms"
  fi

  echo "OK|$checksum|$med_elapsed|$med_wall|$med_ops|$extra_note"
}

printf "| %-26s | %10s | %10s | %11s | %14s | %18s | %-18s |\n" \
  "Benchmark" "Bun (ms)" "Node (ms)" "sunbeam (ms)" "Speedup vs Bun" "Wall sunbeam/Bun" "Checksum Match"
printf "|-%-26s-|-%10s-|-%10s-|-%11s-|-%14s-|-%18s-|-%-18s-|\n" \
  "--------------------------" "----------" "----------" "-----------" "--------------" "------------------" "------------------"

FAILURES=0
declare -a SPEEDUPS=()
declare -a DETAILS=()
declare -a EXTRA_NOTES=()

for bench in "${BENCHES[@]}"; do
  name="$(basename "$bench" .mjs)"
  out_dir="${BENCH_DIR_MAP[$bench]}"
  mod_atom="${BENCH_MOD_MAP[$bench]}"

  bun_res="$(run_timed bun "$BUN_BIN" run "$bench")"
  node_res="$(run_timed node "$NODE_BIN" "$bench")"

  # Build erl command
  # shellcheck disable=SC2206
  erl_extra=( $SUNBEAM_ERL_FLAGS )
  tsb_res="$(run_timed sunbeam "$ERL_BIN" -noshell "${erl_extra[@]}" -pa "$out_dir" -pa "$RT_DIR" "${EXTRA_PA[@]}" -eval "sunbeam_rt:run_entry('${mod_atom}')")"

  IFS='|' read -r bun_st bun_cs bun_ms bun_wall bun_ops bun_note <<< "$bun_res"
  IFS='|' read -r node_st node_cs node_ms node_wall node_ops node_note <<< "$node_res"
  IFS='|' read -r tsb_st tsb_cs tsb_ms tsb_wall tsb_ops tsb_note <<< "$tsb_res"

  if [[ -n "${bun_note:-}" || -n "${node_note:-}" || -n "${tsb_note:-}" ]]; then
    EXTRA_NOTES+=("[$name] Bun: ${bun_note:-N/A} | Node: ${node_note:-N/A} | sunbeam: ${tsb_note:-N/A}")
  fi

  speedup="N/A"
  wall_col="N/A"
  cs_status="MATCH ($tsb_cs)"

  if [[ "$bun_st" != "OK" || "$node_st" != "OK" || "$tsb_st" != "OK" ]]; then
    FAILURES=$((FAILURES + 1))
    cs_status="FAIL"
    DETAILS+=("FAIL [$name]: bun=($bun_res) node=($node_res) sunbeam=($tsb_res)")
  else
    if [[ "$tsb_cs" != "$bun_cs" || "$tsb_cs" != "$node_cs" ]]; then
      FAILURES=$((FAILURES + 1))
      cs_status="MISMATCH!"
      DETAILS+=("MISMATCH [$name]: bun=$bun_cs node=$node_cs sunbeam=$tsb_cs")
    fi
    speedup="$(python3 -c "b=float('$bun_ms'); t=float('$tsb_ms'); print(f'{b/t:.2f}x' if t>0 else 'inf')")"
    wall_col="${tsb_wall}/${bun_wall}"
    SPEEDUPS+=("$(python3 -c "b=float('$bun_ms'); t=float('$tsb_ms'); print(b/t if t>0 else 1.0)")")
  fi

  printf "| %-26s | %10s | %10s | %11s | %14s | %18s | %-18s |\n" \
    "$name" "$bun_ms" "$node_ms" "$tsb_ms" "$speedup" "$wall_col" "$cs_status"
done

echo ""
if [[ ${#SPEEDUPS[@]} -gt 0 ]]; then
  geomean="$(python3 -c 'import math,sys; vals=[float(x) for x in sys.argv[1:] if float(x)>0]; print(f"{math.exp(sum(math.log(v) for v in vals)/len(vals)):.2f}x")' "${SPEEDUPS[@]}")"
  echo "Geometric mean speedup (sunbeam vs Bun, ${#SPEEDUPS[@]} passing benchmarks): $geomean"
fi

if [[ ${#EXTRA_NOTES[@]} -gt 0 ]]; then
  echo ""
  echo "=== EXTRA LATENCY METRICS ==="
  for n in "${EXTRA_NOTES[@]}"; do
    echo "  $n"
  done
fi

if [[ ${#DETAILS[@]} -gt 0 ]]; then
  echo ""
  echo "=== ERRORS / MISMATCHES ==="
  for d in "${DETAILS[@]}"; do
    echo "  $d"
  done
fi

exit "$FAILURES"
