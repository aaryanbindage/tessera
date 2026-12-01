// Single-port SRAM, one read or write per cycle, synchronous read, byte write
// enables. Behavioural model with the port shape of the OpenRAM / DFFRAM
// macros, so the physical flow can replace it with a hard macro of the same
// size: one 32-bit word per row, dout valid the cycle after an enabled read.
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
  logic [31:0] mem [0:WORDS-1];

  always_ff @(posedge clk) begin
    if (en) begin
      for (int b = 0; b < 4; b++)
        if (we[b]) mem[addr][8*b +: 8] <= di[8*b +: 8];
      if (we == 4'd0) dout <= mem[addr];
    end
  end
endmodule
