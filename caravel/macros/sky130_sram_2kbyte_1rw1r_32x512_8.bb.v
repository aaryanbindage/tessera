// Black-box port declaration of the SkyWater 130 OpenRAM macro
// sky130_sram_2kbyte_1rw1r_32x512_8 (32-bit x 512, 1 RW port + 1 R port,
// byte write mask). For synthesis and lint only; the LEF/GDS/liberty come
// from the sky130_sram_macros repository (see caravel/README.md).
/* verilator lint_off UNDRIVEN */
(* blackbox *)
module sky130_sram_2kbyte_1rw1r_32x512_8 (
`ifdef USE_POWER_PINS
  inout         vccd1,
  inout         vssd1,
`endif
  input         clk0,
  input         csb0,     // active-low chip select
  input         web0,     // active-low write enable
  input  [3:0]  wmask0,
  input  [8:0]  addr0,
  input  [31:0] din0,
  output [31:0] dout0,
  input         clk1,
  input         csb1,
  input  [8:0]  addr1,
  output [31:0] dout1
);
endmodule
/* verilator lint_on UNDRIVEN */
