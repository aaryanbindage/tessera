#!/bin/sh
# Map blocks to the SkyWater 130 HD standard cells (typical corner, 25C,
# 1.8 V) and report area and the worst register-to-register logic delay.
#   sh syn/sky130.sh <liberty> [block ...]
# Delay is ABC's static timing on the mapped logic between flip-flops
# (stime), excluding clock-to-q, setup and wires: add ~0.5 ns plus routing.
# Caveat: without placement, ABC buffers high-fanout nets as chains (and
# without buffering, unbuffered loads look far worse), so blocks with very
# wide fanout (the matrix unit) need placement-aware timing (OpenROAD).
LIB=$1; shift
# macOS has no timeout(1); use gtimeout (coreutils) if present, else no limit
TO=$(command -v timeout || command -v gtimeout || true)
BLOCKS=${*:-"tcu_rrarb tcu_lsu tcu_memarb tcu_fpu tcu_fma"}
mkdir -p build/sky130
for top in $BLOCKS; do
  case $top in
    tcu_rrarb)  P="-G N=12" ;;
    tcu_lsu)    P="-G LANES=8 -G DEPTH=12 -G TAGW=20" ;;
    tcu_memarb) P="-G NQUAD=4 -G DEPTH=48" ;;
    tcu_core)   P="-G LANES=8 -G NWAVES=4 -G IMEM_DEPTH=256" ;;
    tcu_scratch) P="-G LANES=8 -G WORDS=1024" ;;
    tcu_l1)     P="-G LANES=8 -G SETS=16 -G DEPTH=12" ;;
    tcu_mxu)    P="" ;;
    tcu_valu)   P="-G LANES=8" ;;
    # the tapeout configuration; gmem banks are SRAM macros (black boxes, not counted)
    tessera_tc) P="-G SCRATCH_WORDS=256 -G L1_SETS=0 -D TESSERA_SKY130_SRAM caravel/macros/sky130_sram_2kbyte_1rw1r_32x512_8.bb.v" ;;
    *)          P="" ;;
  esac
  cat > build/sky130/$top.ys <<YS
plugin -i slang
read_slang -I rtl $P --top $top $(ls rtl/*.sv | tr '\n' ' ')
synth -flatten -booth -top $top
dfflibmap -liberty $LIB
abc -D 5000 -liberty $LIB -dont_use *lpflow* -script +strash;dc2;map,-D,5000;topo;buffer;upsize,-D,5000;dnsize,-D,5000;stime,-p
opt_clean
tee -q -o build/sky130/$top.stat stat -liberty $LIB
YS
  if ${TO:+$TO ${SYN_TIMEOUT:-1200}} yosys -l build/sky130/$top.log build/sky130/$top.ys >/dev/null 2>&1; then
    area=$(grep -m1 "Chip area" build/sky130/$top.stat | grep -oE "[0-9.]+$")
    delay=$(grep -oE "Delay *= *[0-9.]+ ps" build/sky130/$top.log | tail -1 | grep -oE "[0-9.]+")
    echo "$top area_um2=$area logic_delay_ps=$delay"
  else
    echo "$top FAILED_OR_TIMEOUT"
  fi
done
