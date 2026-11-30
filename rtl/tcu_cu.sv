// Tessera Compute Unit: NQUAD quadrants sharing a tile scratch, one global
// memory port and a CU-wide barrier.
//
// Production configuration: LANES = 32, NWAVES = 12, NQUAD = 4, i.e. 128
// lanes and 48 waves per CU, with a 64K-word (256 KB) scratch.
//
// Scratch: one quadrant access per cycle, LANES words wide, chosen
// round-robin among requesters; losers replay. Memory: requests from the
// quadrants are arbitrated round-robin onto one port; the memory answers in
// order, so a FIFO of quadrant ids routes each response back.
module tcu_cu #(
  parameter int          LANES         = 8,
  parameter int          NWAVES        = 4,
  parameter int          NQUAD         = 1,
  parameter int          IMEM_DEPTH    = 256,
  parameter int          SCRATCH_WORDS = 1024,
  parameter logic [31:0] CU_ID         = 32'd0,
  localparam int         NWW           = $clog2(NWAVES * NQUAD + 1)
) (
  input  logic                          clk,
  input  logic                          rst,
  // host
  input  logic                          imem_we,
  input  logic [$clog2(IMEM_DEPTH)-1:0] imem_waddr,
  input  logic [31:0]                   imem_wdata,
  input  logic                          start,
  input  logic [NWW-1:0]                num_waves,
  output logic                          busy,
  output logic                          done,
  // global memory
  output logic                          mem_req_valid,
  input  logic                          mem_req_ready,
  output logic                          mem_req_we,
  output logic                          mem_req_wide,
  output logic [31:0]                   mem_req_addr,
  output logic [LANES*32-1:0]           mem_req_wdata,
  output logic [LANES-1:0]              mem_req_wmask,
  input  logic                          mem_resp_valid,
  input  logic [LANES*32-1:0]           mem_resp_rdata,
  // performance counters
  output logic [31:0]                   perf_cycles,
  output logic [31:0]                   perf_instret
);
  localparam int VW = LANES * 32;
  localparam int QW = (NQUAD > 1) ? $clog2(NQUAD) : 1;

  // ---------------------------------------------------------------- per-quadrant signals
  logic [NQUAD-1:0]  q_busy, q_done, q_bar_all, q_bar_any;
  logic [NQUAD-1:0]  q_scr_req, q_scr_we, q_scr_gnt;
  logic [31:0]       q_scr_addr  [0:NQUAD-1];
  logic [VW-1:0]     q_scr_wdata [0:NQUAD-1];
  logic [LANES-1:0]  q_scr_wmask [0:NQUAD-1];
  logic [NQUAD-1:0]  q_req_valid, q_req_ready, q_req_we, q_req_wide, q_resp_valid;
  logic [31:0]       q_req_addr  [0:NQUAD-1];
  logic [VW-1:0]     q_req_wdata [0:NQUAD-1];
  logic [LANES-1:0]  q_req_wmask [0:NQUAD-1];
  logic [31:0]       q_cycles    [0:NQUAD-1];
  logic [31:0]       q_instret   [0:NQUAD-1];
  logic              bar_release;
  logic [VW-1:0]     scr_rdata;

  for (genvar q = 0; q < NQUAD; q++) begin : g_quad
    tcu_core #(
      .LANES      (LANES),
      .NWAVES     (NWAVES),
      .NQUAD      (NQUAD),
      .QUAD_ID    (q),
      .IMEM_DEPTH (IMEM_DEPTH),
      .CU_ID      (CU_ID)
    ) u_quad (
      .clk            (clk),
      .rst            (rst),
      .imem_we        (imem_we),
      .imem_waddr     (imem_waddr),
      .imem_wdata     (imem_wdata),
      .start          (start),
      .num_waves      (num_waves),
      .busy           (q_busy[q]),
      .done           (q_done[q]),
      .bar_all        (q_bar_all[q]),
      .bar_any        (q_bar_any[q]),
      .bar_release    (bar_release),
      .scr_req        (q_scr_req[q]),
      .scr_we         (q_scr_we[q]),
      .scr_addr       (q_scr_addr[q]),
      .scr_wdata      (q_scr_wdata[q]),
      .scr_wmask      (q_scr_wmask[q]),
      .scr_gnt        (q_scr_gnt[q]),
      .scr_rdata      (scr_rdata),
      .mem_req_valid  (q_req_valid[q]),
      .mem_req_ready  (q_req_ready[q]),
      .mem_req_we     (q_req_we[q]),
      .mem_req_wide   (q_req_wide[q]),
      .mem_req_addr   (q_req_addr[q]),
      .mem_req_wdata  (q_req_wdata[q]),
      .mem_req_wmask  (q_req_wmask[q]),
      .mem_resp_valid (q_resp_valid[q]),
      .mem_resp_rdata (mem_resp_rdata),
      .perf_cycles    (q_cycles[q]),
      .perf_instret   (q_instret[q])
    );
  end

  // Round-robin pick among NQUAD requesters, starting after `last`.
  function automatic logic [QW:0] rr_pick(input logic [NQUAD-1:0] req, input logic [QW-1:0] last);
    logic [QW:0] r;
    /* verilator lint_off UNUSEDSIGNAL */
    int          idx;
    /* verilator lint_on UNUSEDSIGNAL */
    r = '0;
    for (int k = NQUAD; k >= 1; k--) begin
      idx = (int'(last) + k) % NQUAD;
      if (req[idx]) r = {1'b1, QW'(idx)};
    end
    return r;
  endfunction

  // ---------------------------------------------------------------- barrier
  assign bar_release = (&q_bar_all) && (|q_bar_any);

  // ---------------------------------------------------------------- scratch arbiter
  logic [QW-1:0] scr_last;
  logic [QW:0]   scr_pick;
  logic [QW-1:0] scr_sel;

  assign scr_pick  = rr_pick(q_scr_req, scr_last);
  assign scr_sel   = scr_pick[QW-1:0];
  assign q_scr_gnt = scr_pick[QW] ? (NQUAD'(1) << scr_sel) : '0;

  always_ff @(posedge clk) begin
    if (rst)              scr_last <= '0;
    else if (scr_pick[QW]) scr_last <= scr_sel;
  end

  tcu_scratch #(.LANES(LANES), .WORDS(SCRATCH_WORDS)) u_scratch (
    .clk   (clk),
    .req   (scr_pick[QW]),
    .we    (q_scr_we[scr_sel]),
    .addr  (q_scr_addr[scr_sel]),
    .wdata (q_scr_wdata[scr_sel]),
    .wmask (q_scr_wmask[scr_sel]),
    .rdata (scr_rdata)
  );

  // ---------------------------------------------------------------- memory arbiter
  localparam int RD = NQUAD * NWAVES;               // max transactions in flight
  localparam int RW = (RD > 1) ? $clog2(RD) : 1;

  logic [QW-1:0] mem_last;
  logic [QW:0]   mem_pick;
  logic [QW-1:0] mem_sel;
  logic [QW-1:0] route [0:RD-1];
  logic [RW-1:0] r_head, r_tail;
  logic          fire;

  assign mem_pick      = rr_pick(q_req_valid, mem_last);
  assign mem_sel       = mem_pick[QW-1:0];
  assign mem_req_valid = mem_pick[QW];
  assign mem_req_we    = q_req_we[mem_sel];
  assign mem_req_wide  = q_req_wide[mem_sel];
  assign mem_req_addr  = q_req_addr[mem_sel];
  assign mem_req_wdata = q_req_wdata[mem_sel];
  assign mem_req_wmask = q_req_wmask[mem_sel];
  assign fire          = mem_req_valid && mem_req_ready;
  assign q_req_ready   = fire ? (NQUAD'(1) << mem_sel) : '0;
  assign q_resp_valid  = mem_resp_valid ? (NQUAD'(1) << route[r_head]) : '0;

  always_ff @(posedge clk) begin
    if (rst) begin
      mem_last <= '0;
      r_head   <= '0;
      r_tail   <= '0;
    end else begin
      if (fire) begin
        mem_last      <= mem_sel;
        route[r_tail] <= mem_sel;
        r_tail        <= (r_tail == RW'(RD - 1)) ? '0 : r_tail + 1'b1;
      end
      if (mem_resp_valid)
        r_head <= (r_head == RW'(RD - 1)) ? '0 : r_head + 1'b1;
    end
  end

  // ---------------------------------------------------------------- status
  always_comb begin
    perf_instret = 32'd0;
    for (int q = 0; q < NQUAD; q++) perf_instret = perf_instret + q_instret[q];
  end

  assign perf_cycles = q_cycles[0];
  assign busy        = |q_busy;
  assign done        = &q_done;
endmodule
