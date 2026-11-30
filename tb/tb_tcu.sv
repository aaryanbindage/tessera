// Testbench for tcu_core. Loads a program and global memory image, launches
// the waves, runs to completion and dumps global memory.
//
// Plusargs:
//   +prog=<hex>  +mem_in=<hex>  +mem_out=<hex>  +waves=<n>
//   +lat=<cycles>    memory base latency (default 3)
//   +jitter=<cycles> extra random latency 0..jitter (default 0)
//   +seed=<n>        random seed for jitter
//   +stall=<pct>     percent of cycles the memory refuses new requests (default 0)
//   +maxcycles=<n>   timeout (default 200000)
`timescale 1ns/1ps
module tb_tcu #(
  parameter int LANES         = 8,
  parameter int NWAVES        = 4,
  parameter int NQUAD         = 1,
  parameter int SCRATCH_WORDS = 1024,
  parameter int L1_SETS       = 64,
  parameter int GMEM_WORDS    = 4096
);
  localparam int IMEM_DEPTH = 256;
  localparam int VW         = LANES * 32;
  localparam int NWW        = $clog2(NWAVES * NQUAD + 1);

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #5 clk = ~clk;

  logic                          imem_we = 1'b0;
  logic [$clog2(IMEM_DEPTH)-1:0] imem_waddr = '0;
  logic [31:0]                   imem_wdata = '0;
  logic                          start = 1'b0;
  logic [NWW-1:0]                num_waves = '0;
  logic                          busy, done;
  logic                          mem_req_valid, mem_req_ready, mem_req_we, mem_req_wide;
  logic [31:0]                   mem_req_addr;
  logic [VW-1:0]                 mem_req_wdata;
  logic [LANES-1:0]              mem_req_wmask;
  logic                          mem_resp_valid;
  logic [VW-1:0]                 mem_resp_rdata;
  logic [31:0]                   perf_cycles, perf_instret, perf_l1_hits;

  tcu_cu #(
    .LANES         (LANES),
    .NWAVES        (NWAVES),
    .NQUAD         (NQUAD),
    .IMEM_DEPTH    (IMEM_DEPTH),
    .SCRATCH_WORDS (SCRATCH_WORDS),
    .L1_SETS       (L1_SETS)
  ) dut (.*);

  // ---------------------------------------------------------------- memory model
  // Pipelined memory: accepts one request per cycle, completes each after
  // lat + random(0..jitter) cycles, and responds strictly in request order.
  localparam int QD = 16;

  logic [31:0]      gmem [0:GMEM_WORDS-1];
  logic [31:0]      prog [0:IMEM_DEPTH-1];
  int               lat = 3, jitter = 0, seed = 1, stall = 0;
  logic             stall_now = 1'b0;
  bit               trace = 0;

  longint           q_due   [0:QD-1];
  logic             q_we    [0:QD-1];
  logic             q_wide  [0:QD-1];
  logic [31:0]      q_addr  [0:QD-1];
  logic [VW-1:0]    q_wdata [0:QD-1];
  logic [LANES-1:0] q_wmask [0:QD-1];
  int               q_head = 0, q_tail = 0, q_cnt = 0;
  longint           now = 0, last_due = 0;

  assign mem_req_ready = (q_cnt < QD) && !stall_now;

  always @(posedge clk) stall_now <= (stall > 0) && (($urandom % 100) < stall);

  always @(posedge clk) begin : memq
    int     pop, push;
    longint due;
    pop  = 0;
    push = 0;
    now <= now + 1;
    mem_resp_valid <= 1'b0;
    if (q_cnt > 0 && q_due[q_head] <= now) begin
      for (int i = 0; i < LANES; i++) begin
        if (q_wide[q_head] || i == 0) begin
          if (q_we[q_head]) begin
            if (q_wmask[q_head][i]) gmem[(q_addr[q_head] + i) % GMEM_WORDS] <= q_wdata[q_head][32*i +: 32];
            mem_resp_rdata[32*i +: 32] <= 32'd0;
          end else begin
            mem_resp_rdata[32*i +: 32] <= gmem[(q_addr[q_head] + i) % GMEM_WORDS];
          end
        end else begin
          mem_resp_rdata[32*i +: 32] <= 32'd0;
        end
      end
      mem_resp_valid <= 1'b1;
      q_head <= (q_head + 1) % QD;
      pop = 1;
    end
    if (mem_req_valid && mem_req_ready) begin
      if (trace) $display("MEMREQ t=%0d we=%0d addr=%0d", now, mem_req_we, mem_req_addr);
      due = now + lat + ((jitter > 0) ? ($urandom % (jitter + 1)) : 0);
      if (due <= last_due) due = last_due + 1;
      last_due        <= due;
      q_due[q_tail]   <= due;
      q_we[q_tail]    <= mem_req_we;
      q_wide[q_tail]  <= mem_req_wide;
      q_addr[q_tail]  <= mem_req_addr;
      q_wdata[q_tail] <= mem_req_wdata;
      q_wmask[q_tail] <= mem_req_wmask;
      q_tail <= (q_tail + 1) % QD;
      push = 1;
    end
    q_cnt <= q_cnt + push - pop;
  end

  // ---------------------------------------------------------------- test flow
  string prog_f, min_f, mout_f;
  int    nw = 1, maxc = 200000, cyc;

  initial begin
    if (!$value$plusargs("prog=%s", prog_f) || !$value$plusargs("mem_in=%s", min_f) ||
        !$value$plusargs("mem_out=%s", mout_f)) begin
      $display("TCU_ERROR missing +prog, +mem_in or +mem_out");
      $finish;
    end
    void'($value$plusargs("waves=%d", nw));
    void'($value$plusargs("lat=%d", lat));
    void'($value$plusargs("jitter=%d", jitter));
    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("stall=%d", stall));
    trace = $test$plusargs("trace");
    void'($value$plusargs("maxcycles=%d", maxc));
    void'($urandom(seed));

    $readmemh(prog_f, prog);
    $readmemh(min_f, gmem);

    repeat (3) @(posedge clk);
    rst = 1'b0;

    for (int i = 0; i < IMEM_DEPTH; i++) begin
      @(negedge clk);
      imem_we    = 1'b1;
      imem_waddr = i;
      imem_wdata = prog[i];
    end
    @(negedge clk);
    imem_we   = 1'b0;
    start     = 1'b1;
    num_waves = nw;
    @(negedge clk);
    start = 1'b0;

    cyc = 0;
    while (!done && cyc < maxc) begin
      @(posedge clk);
      cyc++;
    end

    if (!done) $display("TCU_TIMEOUT after %0d cycles", cyc);
    $writememh(mout_f, gmem);
    $display("TCU_RESULT cycles=%0d instret=%0d l1_hits=%0d", perf_cycles, perf_instret, perf_l1_hits);
    $finish;
  end
endmodule
