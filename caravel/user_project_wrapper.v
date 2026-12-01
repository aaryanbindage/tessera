// Caravel user_project_wrapper for the Tessera test chip.
//
// Wishbone: the management SoC reaches the chip at 0x3000_0000 (map in
//   rtl/tessera_tc.sv). Clock and reset are the Wishbone clock and reset.
// user_irq[0]: launch finished.
// GPIO: mprj_io[8] = busy, mprj_io[9] = done (outputs). Pads 0-7 stay with
//   the management SoC (JTAG, flash, UART); all other pads are inputs.
// Logic analyzer: unused.
// tessera_tc is hardened as a macro (with its SRAM macros inside) and placed
// in this wrapper, as in the caravel_user_project flow.
`default_nettype none
module user_project_wrapper #(
  parameter BITS = 32
) (
`ifdef USE_POWER_PINS
  inout vdda1, inout vdda2, inout vssa1, inout vssa2,
  inout vccd1, inout vccd2, inout vssd1, inout vssd2,
`endif
  input          wb_clk_i,
  input          wb_rst_i,
  input          wbs_stb_i,
  input          wbs_cyc_i,
  input          wbs_we_i,
  input  [3:0]   wbs_sel_i,
  input  [31:0]  wbs_dat_i,
  input  [31:0]  wbs_adr_i,
  output         wbs_ack_o,
  output [31:0]  wbs_dat_o,
  input  [127:0] la_data_in,
  output [127:0] la_data_out,
  input  [127:0] la_oenb,
  input  [37:0]  io_in,
  output [37:0]  io_out,
  output [37:0]  io_oeb,
  inout  [28:0]  analog_io,
  input          user_clock2,
  output [2:0]   user_irq
);
  wire busy, done, irq;

  tessera_tc u_tessera (
`ifdef USE_POWER_PINS
    .vccd1    (vccd1),
    .vssd1    (vssd1),
`endif
    .clk      (wb_clk_i),
    .rst      (wb_rst_i),
    .wb_stb   (wbs_stb_i),
    .wb_cyc   (wbs_cyc_i),
    .wb_we    (wbs_we_i),
    .wb_sel   (wbs_sel_i),
    .wb_adr   (wbs_adr_i),
    .wb_dat_i (wbs_dat_i),
    .wb_ack   (wbs_ack_o),
    .wb_dat_o (wbs_dat_o),
    .irq      (irq),
    .busy     (busy),
    .done     (done)
  );

  assign user_irq    = {2'b00, irq};
  assign io_out      = {28'd0, done, busy, 8'd0};
  assign io_oeb      = {28'h_fff_ffff, 1'b0, 1'b0, 8'hff};
  assign la_data_out = 128'd0;
endmodule
`default_nettype wire
