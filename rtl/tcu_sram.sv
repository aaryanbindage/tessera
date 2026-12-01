// Single-port SRAM, one read or write per cycle, synchronous read, byte write
// enables. Behavioural model with the port shape of the OpenRAM / DFFRAM
// macros, so the physical flow can replace it with a hard macro of the same
// size: one 32-bit word per row, dout valid the cycle after an enabled read.
//
// With TESSERA_SKY130_SRAM defined, 512-word instances become the SkyWater
// 130 OpenRAM macro sky130_sram_2kbyte_1rw1r_32x512_8 (its read-only second
// port is unused). Other sizes stay behavioural (flip-flops).
module tcu_sram #(
  parameter int WORDS = 256,
  parameter int AW    = $clog2(WORDS)
) (
  input  logic          clk,
  input  logic          en,
  input  logic [3:0]    we,      // byte enables; all zero = read
  input  logic [AW-1:0] addr,
  input  logic [31:0]   di,
  output logic [31:0]   dout
);
`ifdef TESSERA_SKY130_SRAM
  if (WORDS == 512) begin : g_macro
    /* verilator lint_off PINCONNECTEMPTY */
    sky130_sram_2kbyte_1rw1r_32x512_8 u_macro (
      .clk0   (clk),
      .csb0   (!en),
      .web0   (we == 4'd0),
      .wmask0 (we),
      .addr0  (9'(addr)),
      .din0   (di),
      .dout0  (dout),
      .clk1   (clk),
      .csb1   (1'b1),
      .addr1  (9'd0),
      .dout1  ()
    );
    /* verilator lint_on PINCONNECTEMPTY */
  end else begin : g_flops
`endif
  logic [31:0] mem [0:WORDS-1];

  always_ff @(posedge clk) begin
    if (en) begin
      for (int b = 0; b < 4; b++)
        if (we[b]) mem[addr][8*b +: 8] <= di[8*b +: 8];
      if (we == 4'd0) dout <= mem[addr];
    end
  end
`ifdef TESSERA_SKY130_SRAM
  end
`endif
endmodule
