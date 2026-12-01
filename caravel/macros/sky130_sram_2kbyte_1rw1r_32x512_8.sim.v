// Functional simulation model of sky130_sram_2kbyte_1rw1r_32x512_8, for
// checking how tcu_sram drives the macro (active-low selects, byte mask).
// Port 0: on a rising clk0 with csb0 low, writes the bytes enabled in
// wmask0 when web0 is low, otherwise reads addr0 into dout0. Port 1 reads.
// No timing: use the vendor model for timing-annotated simulation.
module sky130_sram_2kbyte_1rw1r_32x512_8 (
`ifdef USE_POWER_PINS
  inout             vccd1,
  inout             vssd1,
`endif
  input             clk0,
  input             csb0,
  input             web0,
  input      [3:0]  wmask0,
  input      [8:0]  addr0,
  input      [31:0] din0,
  output reg [31:0] dout0,
  input             clk1,
  input             csb1,
  input      [8:0]  addr1,
  output reg [31:0] dout1
);
  reg [31:0] mem [0:511];
  integer b;

  always @(posedge clk0) begin
    if (!csb0) begin
      if (!web0) begin
        for (b = 0; b < 4; b = b + 1)
          if (wmask0[b]) mem[addr0][8*b +: 8] <= din0[8*b +: 8];
        dout0 <= 32'bx;
      end else begin
        dout0 <= mem[addr0];
      end
    end
  end

  always @(posedge clk1)
    if (!csb1) dout1 <= mem[addr1];
endmodule
