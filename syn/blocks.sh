#!/bin/sh
# Per-block gate-level synthesis (generic gates) with a time limit per block.
# Reports cell count and longest combinational path (logic levels).
#   sh syn/blocks.sh [seconds per block]
T=${1:-600}
mkdir -p build/syn
for spec in "tcu_rrarb:-G N=12" "tcu_lsu:-G LANES=8 -G DEPTH=12 -G TAGW=20" "tcu_memarb:-G NQUAD=4 -G DEPTH=48" \
            "tcu_scratch:-G LANES=8 -G WORDS=1024" "tcu_fpu:" "tcu_fma:" "tcu_l1:-G LANES=8 -G SETS=16 -G DEPTH=12"; do
  top=${spec%%:*}; params=${spec#*:}
  cat > build/syn/$top.ys <<YS
plugin -i slang
read_slang -I rtl $params --top $top rtl/$top.sv
synth -flatten -booth -top $top -noabc
abc -g AND,NAND,OR,NOR,XOR,XNOR,ANDNOT,ORNOT,MUX
opt_clean
tee -q -o build/syn/$top.stat stat
tee -q -o build/syn/$top.ltp ltp -noff
YS
  if timeout $T yosys -q -l build/syn/$top.log build/syn/$top.ys >/dev/null 2>&1; then
    cells=$(grep -m1 -E "Number of cells|cells$" build/syn/$top.stat | grep -oE "[0-9]+" | head -1)
    depth=$(grep -oE "length=[0-9]+" build/syn/$top.ltp | head -1 | cut -d= -f2)
    echo "$top cells=$cells depth=$depth"
  else
    echo "$top FAILED_OR_TIMEOUT"
  fi
done
