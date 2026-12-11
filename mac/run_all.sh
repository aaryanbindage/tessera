#!/usr/bin/env bash
# Tessera full check on an Apple-silicon Mac: everything the Windows machine
# could not do (whole-core synthesis) plus the full regression, in parallel.
#
#   ./mac/run_all.sh              # setup + tests + formal + synthesis (~1-3 h)
#   ./mac/run_all.sh --quick      # setup + tests only, fewer random programs
#   ./mac/run_all.sh --push       # also commit the report to results/ and push
#   JOBS=12 ./mac/run_all.sh      # limit parallelism (default: all cores)
#
# Downloads OSS CAD Suite (yosys + slang, iverilog, verilator, sby) and the
# sky130 HD liberty into $TOOLS (default ~/tools) if they are not there yet.
# The summary is written to build/mac/summary.md and printed at the end.
#
# Known state going in: the tc_tapeout config (scratch 256, no L1) fails its
# random programs; the soak stage collects failing seeds for debugging.

cd "$(dirname "$0")/.."
ROOT=$(pwd)

QUICK=0; PUSH=0
for a in "$@"; do
  case $a in
    --quick) QUICK=1 ;;
    --push)  PUSH=1 ;;
    -h|--help) sed -n 2,16p "$0"; exit 0 ;;
    *) echo "unknown option $a"; exit 2 ;;
  esac
done

TOOLS=${TOOLS:-$HOME/tools}
JOBS=${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || nproc)}
OUT=$ROOT/build/mac
LOGS=$OUT/logs
rm -rf "$OUT"; mkdir -p "$LOGS"
SUMMARY=$OUT/summary.md
T0=$(date +%s)

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

# ----------------------------------------------------------------------------- setup
if ! command -v yosys >/dev/null || ! command -v iverilog >/dev/null || ! command -v sby >/dev/null; then
  if [ ! -f "$TOOLS/oss-cad-suite/environment" ]; then
    log "downloading OSS CAD Suite (darwin-arm64) to $TOOLS"
    mkdir -p "$TOOLS"
    url=$(curl -fsSL https://api.github.com/repos/YosysHQ/oss-cad-suite-build/releases/latest |
          grep -o '"browser_download_url": "[^"]*darwin-arm64[^"]*\.tgz"' | head -1 | cut -d'"' -f4)
    [ -n "$url" ] || { echo "could not find an OSS CAD Suite release"; exit 1; }
    curl -fL --progress-bar "$url" | tar -xz -C "$TOOLS" || exit 1
  fi
  # shellcheck disable=SC1091
  source "$TOOLS/oss-cad-suite/environment"
fi
command -v python3 >/dev/null || { echo "python3 not found (xcode-select --install)"; exit 1; }

LIB=$TOOLS/pdk/sky130_hd/sky130_fd_sc_hd__tt_025C_1v80.lib
if [ ! -s "$LIB" ]; then
  log "downloading sky130_fd_sc_hd typical liberty"
  mkdir -p "$(dirname "$LIB")"
  curl -fsSL -o "$LIB" \
    https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/master/flow/platforms/sky130hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib \
    || { echo "liberty download failed"; exit 1; }
fi
yosys -p "plugin -i slang" >/dev/null 2>&1 || { echo "yosys has no slang plugin; use OSS CAD Suite's yosys"; exit 1; }

{
  echo "# Tessera Mac run $(date '+%Y-%m-%d %H:%M')"
  echo
  echo "- commit: \`$(git rev-parse --short HEAD 2>/dev/null)\`"
  echo "- machine: $(sysctl -n machdep.cpu.brand_string 2>/dev/null), $(sysctl -n hw.ncpu 2>/dev/null) cores, $(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 )) GB; jobs $JOBS"
  echo "- $(yosys -V | head -1); $(iverilog -V 2>/dev/null | head -1)"
  echo
} > "$SUMMARY"

# ----------------------------------------------------------------------------- job pool
# bash 3.2 (macOS) has no wait -n: poll the number of running jobs.
throttle() { while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 1; done; }
# bg NAME CMD...: run in the background, log to $LOGS/NAME.log, record exit
# code, elapsed seconds and peak memory (from /usr/bin/time -l).
bg() {
  local name=$1; shift
  throttle
  (
    s=$(date +%s)
    /usr/bin/time -l "$@" > "$LOGS/$name.log" 2> "$LOGS/$name.time"
    echo "$? $(( $(date +%s) - s ))" > "$LOGS/$name.rc"
  ) &
  log "started $name"
}
peak_gb() {
  awk '/maximum resident set size/ {printf "%.1f", $1/1073741824}' "$LOGS/$1.time" 2>/dev/null
}

# ----------------------------------------------------------------------------- stage 1: simulation
log "stage 1: regression, demo and random soak"
CONFIGS="quad cu4 tc tc_sram tc_tapeout prod"
for c in $CONFIGS; do
  if [ $QUICK = 1 ]; then r=10; [ $c = prod ] && r=2; bg "test_$c" python3 tools/run_tests.py --config $c --random $r --build-dir "$OUT/sim/$c"
  else bg "test_$c" python3 tools/run_tests.py --config $c --build-dir "$OUT/sim/$c"; fi
done
bg demo python3 tools/demo_mandelbrot.py --config cu4
if [ $QUICK = 0 ]; then
  # extra constrained-random programs, different seeds, on the fast configs
  for s in 101 102 103 104; do
    bg "soak_quad_$s" python3 tools/run_tests.py --config quad --random 150 --seed $s --build-dir "$OUT/sim/soak_quad_$s"
    bg "soak_tc_tapeout_$s" python3 tools/run_tests.py --config tc_tapeout --random 60 --seed $s --build-dir "$OUT/sim/soak_tc_tapeout_$s"
  done
fi

# ----------------------------------------------------------------------------- stage 2: formal
if [ $QUICK = 0 ]; then
  log "stage 2: formal proofs"
  for f in rrarb lsu memarb; do bg "formal_$f" sh -c "cd formal && sby -f $f.sby"; done
fi

# ----------------------------------------------------------------------------- stage 3: synthesis
if [ $QUICK = 0 ]; then
  log "stage 3: sky130 synthesis"
  export SYN_TIMEOUT=${SYN_TIMEOUT:-14400}
  for b in tcu_rrarb tcu_lsu tcu_memarb tcu_fma tcu_valu tcu_mxu tcu_scratch tcu_l1; do
    bg "syn_$b" sh syn/sky130.sh "$LIB" $b
  done
  bg export sh syn/export.sh
  # the big ones in sequence so two of them never share the 64 GB
  bg syn_big sh -c "sh syn/sky130.sh '$LIB' tcu_core; sh syn/sky130.sh '$LIB' tessera_tc"
fi

log "waiting for $(jobs -rp | wc -l | tr -d ' ') jobs (logs in $LOGS)"
while [ "$(jobs -rp | wc -l)" -gt 0 ]; do
  sleep 60
  log "still running: $(jobs -rp | wc -l | tr -d ' ') jobs"
done
wait

# ----------------------------------------------------------------------------- report
status() { # name -> "ok"/"FAIL (rc)" , seconds, peak GB
  local rc t
  read -r rc t < "$LOGS/$1.rc" 2>/dev/null || { echo "| $1 | not run | | |"; return; }
  [ "$rc" = 0 ] && rc=ok || rc="FAIL ($rc)"
  echo "| $1 | $rc | $(( t / 60 ))m$(( t % 60 ))s | $(peak_gb "$1") |"
}
{
  echo "## Simulation"
  echo
  echo "| job | result | time | peak GB |"; echo "|---|---|---|---|"
  for f in "$LOGS"/test_*.rc "$LOGS"/soak_*.rc "$LOGS"/demo.rc; do
    [ -f "$f" ] && status "$(basename "$f" .rc)"
  done
  echo
  echo '```'
  for f in "$LOGS"/test_*.log "$LOGS"/soak_*.log; do
    [ -f "$f" ] && printf '%-28s %s\n' "$(basename "$f" .log)" "$(grep -E 'tests passed' "$f" | tail -1)"
  done
  echo
  echo "failures:"
  grep -h "FAIL" "$LOGS"/test_*.log "$LOGS"/soak_*.log 2>/dev/null | head -60
  echo
  tail -3 "$LOGS/demo.log" 2>/dev/null
  echo '```'
  if [ $QUICK = 0 ]; then
    echo
    echo "## Formal"
    echo
    echo "| job | result | time | peak GB |"; echo "|---|---|---|---|"
    for f in rrarb lsu memarb; do status "formal_$f"; done
    echo
    echo '```'
    grep -hE "DONE \((PASS|FAIL|ERROR|UNKNOWN)" "$LOGS"/formal_*.log 2>/dev/null
    echo '```'
    echo
    echo "## sky130 synthesis (tt corner, pre-placement)"
    echo
    echo "| job | result | time | peak GB |"; echo "|---|---|---|---|"
    for f in "$LOGS"/syn_*.rc "$LOGS"/export.rc; do [ -f "$f" ] && status "$(basename "$f" .rc)"; done
    echo
    echo '```'
    cat "$LOGS"/syn_*.log 2>/dev/null | grep -E "area_um2|FAILED"
    grep -h "SRAM macro" "$LOGS/export.log" 2>/dev/null
    for top in tcu_core tessera_tc tcu_mxu; do
      [ -f "build/sky130/$top.log" ] && { echo "$top worst path:"; grep -E "Start-point|End-point" "build/sky130/$top.log" | tail -2; }
    done
    echo '```'
  fi
  echo
  echo "Total wall time: $(( ($(date +%s) - T0) / 60 )) min"
} >> "$SUMMARY"

cat "$SUMMARY"

if [ $PUSH = 1 ]; then
  dest=results/mac-$(date +%Y%m%d-%H%M)
  mkdir -p "$dest/logs"
  cp "$SUMMARY" "$dest/"
  # keep the logs small enough for git: tails only
  for f in "$LOGS"/*.log; do tail -200 "$f" > "$dest/logs/$(basename "$f")"; done
  cp build/sky130/*.stat "$dest/logs/" 2>/dev/null
  git add "$dest" && git commit -q -m "Mac run results $(basename "$dest")" && git push -q && log "pushed $dest"
fi
