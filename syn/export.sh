#!/bin/sh
# Export the test chip as one plain-Verilog file for the physical flow, which
# reads Verilog-2005 better than SystemVerilog. Elaborates with slang, keeps
# the SRAM macros as black boxes, flattens everything else.
#   sh syn/export.sh            -> build/caravel/tessera_tc.v
set -e
mkdir -p build/caravel
cat > build/caravel/export.ys <<YS
plugin -i slang
read_slang -I rtl -D TESSERA_SKY130_SRAM --top tessera_tc $(ls rtl/*.sv | tr '\n' ' ') caravel/macros/sky130_sram_2kbyte_1rw1r_32x512_8.bb.v
hierarchy -top tessera_tc
proc
flatten
opt_clean
rename -top tessera_tc
write_verilog -noattr build/caravel/tessera_tc.v
YS
yosys -q -l build/caravel/export.log build/caravel/export.ys
grep -c "sky130_sram_2kbyte_1rw1r_32x512_8 " build/caravel/tessera_tc.v | sed 's/^/SRAM macro instances: /'
