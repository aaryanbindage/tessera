// Testbench for tcu_core. Loads a program and global memory image, launches
// the waves, runs to completion and dumps global memory.
//
// Plusargs:
//   +prog=<hex>  +mem_in=<hex>  +mem_out=<hex>  +waves=<n>
//   +lat=<cycles>    memory base latency (default 3)
//   +jitter=<cycles> extra random latency 0..jitter (default 0)
//   +seed=<n>        random seed for jitter
//   +maxcycles=<n>   timeout (default 200000)
`timescale 1ns/1ps
module tb_tcu;
  localparam int LANES      = 8;
  localparam int NWAVES     = 4;
  localparam int IMEM_DEPTH = 256;
  localparam int GMEM_WORDS = 4096;
  localparam int VW         = LANES * 32;

  logic clk = 1'b0;
  logic rst = 1'b1;
  always #5 clk = ~clk;

  logic                          imem_we = 1'b0;
  logic [$clog2(IMEM_DEPTH)-1:0] imem_waddr = '0;
  logic [31:0]                   imem_wdata = '0;
  logic                          start = 1'b0;
  logic [$clog2(NWAVES):0]       num_waves = '0;
  logic                          busy, done;
  logic                          mem_req_valid, mem_req_ready, mem_req_we, mem_req_wide;
  logic [31:0]                   mem_req_addr;
  logic [VW-1:0]                 mem_req_wdata;
  logic [LANES-1:0]              mem_req_wmask;
  logic                          mem_resp_valid;
  logic [VW-1:0]                 mem_resp_rdata;
  logic [31:0]                   perf_cycles, perf_instret;

  tcu_core #(.LANES(LANES), .NWAVES(NWAVES), .IMEM_DEPTH(IMEM_DEPTH)) dut (.*);

  // ---------------------------------------------------------------- memory model
  logic [31:0]      gmem [0:GMEM_WORDS-1];
  logic [31:0]      prog [0:IMEM_DEPTH-1];
  int               lat = 3, jitter = 0, seed = 1;
  logic             m_busy = 1'b0;
  int               m_cnt;
  logic             m_we, m_wide;
  logic [31:0]      m_addr;
  logic [VW-1:0]    m_wdata;
  logic [LANES-1:0] m_wmask;

  assign mem_req_ready = !m_busy;

  always @(posedge clk) begin
    mem_resp_valid <= 1'b0;
    if (!m_busy && mem_req_valid) begin
      m_busy  <= 1'b1;
      m_cnt   <= lat + ((jitter > 0) ? ($urandom % (jitter + 1)) : 0);
      m_we    <= mem_req_we;
      m_wide  <= mem_req_wide;
      m_addr  <= mem_req_addr;
      m_wdata <= mem_req_wdata;
      m_wmask <= mem_req_wmask;
    end else if (m_busy) begin
      if (m_cnt == 0) begin
        m_busy         <= 1'b0;
        mem_resp_valid <= 1'b1;
        for (int i = 0; i < LANES; i++) begin
          if (m_wide || i == 0) begin
            if (m_we) begin
              if (m_wmask[i]) gmem[(m_addr + i) % GMEM_WORDS] <= m_wdata[32*i +: 32];
              mem_resp_rdata[32*i +: 32] <= 32'd0;
            end else begin
              mem_resp_rdata[32*i +: 32] <= gmem[(m_addr + i) % GMEM_WORDS];
            end
          end else begin
            mem_resp_rdata[32*i +: 32] <= 32'd0;
          end
        end
      end else begin
        m_cnt <= m_cnt - 1;
      end
    end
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
    $display("TCU_RESULT cycles=%0d instret=%0d", perf_cycles, perf_instret);
    $finish;
  end
endmodule
