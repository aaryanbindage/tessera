// Chip-level testbench for tessera_tc. Everything goes through the Wishbone
// port, as the Caravel management CPU would do it: load the program and the
// memory image, launch, poll for done, read the counters and memory back.
//
// Plusargs: +prog=<hex> +mem_in=<hex> +mem_out=<hex> +waves=<n> +maxcycles=<n>
// (+lat, +jitter, +stall and +seed are accepted and ignored: the memory is
// on-chip SRAM.) Prints the same TCU_RESULT line as tb_tcu.
`timescale 1ns/1ps
module tb_tc #(
  parameter int LANES         = 8,
  parameter int NWAVES        = 4,
  parameter int NQUAD         = 1,
  parameter int SCRATCH_WORDS = 1024,
  parameter int L1_SETS       = 0,
  parameter int GMEM_WORDS    = 4096
);
  localparam int IMEM_DEPTH = 256;

  localparam logic [31:0] A_CTRL = 32'h3000_0000, A_CYCLES = 32'h3000_0004,
                          A_INSTRET = 32'h3000_0008, A_L1HITS = 32'h3000_000C,
                          A_ID = 32'h3000_0010, A_IMEM = 32'h3010_0000, A_GMEM = 32'h3020_0000;

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #5 clk = ~clk;

  logic        wb_stb = 1'b0, wb_cyc = 1'b0, wb_we = 1'b0;
  logic [3:0]  wb_sel = 4'hF;
  logic [31:0] wb_adr = '0, wb_dat_i = '0;
  logic        wb_ack;
  logic [31:0] wb_dat_o;
  logic        irq, busy, done;

  tessera_tc #(
    .LANES         (LANES),
    .NWAVES        (NWAVES),
    .NQUAD         (NQUAD),
    .IMEM_DEPTH    (IMEM_DEPTH),
    .SCRATCH_WORDS (SCRATCH_WORDS),
    .L1_SETS       (L1_SETS),
    .GMEM_WORDS    (GMEM_WORDS)
  ) dut (.*);

  int bus_cycles = 0;

  task automatic wb_xfer(input logic we, input logic [31:0] a, input logic [31:0] d,
                         output logic [31:0] q);
    int n;
    @(negedge clk);
    wb_stb   = 1'b1;
    wb_cyc   = 1'b1;
    wb_we    = we;
    wb_adr   = a;
    wb_dat_i = d;
    n        = 0;
    do begin
      @(posedge clk);
      #1;
      n++;
      if (n > 1000) begin
        $display("TCU_ERROR wishbone timeout at %h", a);
        $finish;
      end
    end while (!wb_ack);
    q = wb_dat_o;
    bus_cycles += n;
    @(negedge clk);
    wb_stb = 1'b0;
    wb_cyc = 1'b0;
    wb_we  = 1'b0;
  endtask

  task automatic wb_write(input logic [31:0] a, input logic [31:0] d);
    logic [31:0] unused;
    wb_xfer(1'b1, a, d, unused);
  endtask

  task automatic wb_read(input logic [31:0] a, output logic [31:0] q);
    wb_xfer(1'b0, a, 32'd0, q);
  endtask

  logic [31:0] gmem [0:GMEM_WORDS-1];
  logic [31:0] prog [0:IMEM_DEPTH-1];
  string       prog_f, min_f, mout_f;
  int          nw = 1, maxc = 200000, polls;
  logic [31:0] st, cyc, ins, hits, id, probe, probe0;
  int          probe_bad = 0;

  initial begin
    if (!$value$plusargs("prog=%s", prog_f) || !$value$plusargs("mem_in=%s", min_f) ||
        !$value$plusargs("mem_out=%s", mout_f)) begin
      $display("TCU_ERROR missing +prog, +mem_in or +mem_out");
      $finish;
    end
    void'($value$plusargs("waves=%d", nw));
    void'($value$plusargs("maxcycles=%d", maxc));
    $readmemh(prog_f, prog);
    $readmemh(min_f, gmem);

    repeat (3) @(posedge clk);
    rst = 1'b0;

    wb_read(A_ID, id);
    if (id !== 32'h54455331) begin
      $display("TCU_ERROR bad chip ID %h", id);
      $finish;
    end
    for (int i = 0; i < IMEM_DEPTH; i++) wb_write(A_IMEM + 4 * i, prog[i]);
    for (int i = 0; i < GMEM_WORDS; i++) wb_write(A_GMEM + 4 * i, gmem[i]);

    // While the CU runs, the host also reads the last memory word, which
    // competes with the CU for the banks: it must still get correct data.
    probe0 = gmem[GMEM_WORDS-1];
    wb_write(A_CTRL, (nw << 8) | 1);
    polls = 0;
    do begin
      repeat (16) @(posedge clk);
      wb_read(A_GMEM + 4 * (GMEM_WORDS - 1), probe);
      if (probe !== probe0) probe_bad++;
      wb_read(A_CTRL, st);
      polls++;
    end while (!st[1] && polls * 20 < maxc);
    if (!st[1]) $display("TCU_TIMEOUT after %0d polls", polls);
    if (!irq) $display("TCU_ERROR done without irq");

    wb_read(A_CYCLES, cyc);
    wb_read(A_INSTRET, ins);
    wb_read(A_L1HITS, hits);
    for (int i = 0; i < GMEM_WORDS; i++) wb_read(A_GMEM + 4 * i, gmem[i]);
    // (only meaningful if the program left the probed word alone)
    if (probe_bad != 0 && gmem[GMEM_WORDS-1] === probe0)
      $display("TCU_ERROR %0d host reads during the run returned wrong data", probe_bad);
    $writememh(mout_f, gmem);
    $display("TCU_RESULT cycles=%0d instret=%0d l1_hits=%0d", cyc, ins, hits);
    $finish;
  end
endmodule
