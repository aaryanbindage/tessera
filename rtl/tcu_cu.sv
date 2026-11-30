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
  parameter int          L1_SETS       = 64,    // L1 lines of LANES words; 0 = no L1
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
  output logic [31:0]                   perf_instret,
  output logic [31:0]                   perf_l1_hits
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
  logic [VW-1:0]     a_resp_rdata;   // memory responses after the L1
  logic              l1_idle;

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
      .mem_resp_rdata (a_resp_rdata),
      .perf_cycles    (q_cycles[q]),
      .perf_instret   (q_instret[q])
    );
  end

  // ---------------------------------------------------------------- barrier
  assign bar_release = (&q_bar_all) && (|q_bar_any);

  // ---------------------------------------------------------------- scratch arbiter
  // One quadrant per cycle, round-robin; losers replay. Proven starvation-free.
  logic          scr_valid;
  logic [QW-1:0] scr_sel;

  tcu_rrarb #(.N(NQUAD)) u_scr_arb (
    .clk    (clk),
    .rst    (rst),
    .req    (q_scr_req),
    .accept (1'b1),
    .valid  (scr_valid),
    .sel    (scr_sel),
    .gnt    (q_scr_gnt)
  );

  tcu_scratch #(.LANES(LANES), .WORDS(SCRATCH_WORDS)) u_scratch (
    .clk   (clk),
    .req   (scr_valid),
    .we    (q_scr_we[scr_sel]),
    .addr  (q_scr_addr[scr_sel]),
    .wdata (q_scr_wdata[scr_sel]),
    .wmask (q_scr_wmask[scr_sel]),
    .rdata (scr_rdata)
  );

  // ---------------------------------------------------------------- memory arbiter
  // Formally verified in isolation (formal/memarb.sby): responses reach the
  // quadrant that issued the request, and a waiting quadrant is served after
  // at most NQUAD-1 others.
  logic [QW-1:0]    mem_sel;
  logic             a_valid, a_ready, a_resp_valid;

  tcu_memarb #(.NQUAD(NQUAD), .DEPTH(NQUAD * NWAVES)) u_memarb (
    .clk            (clk),
    .rst            (rst),
    .q_req_valid    (q_req_valid),
    .q_req_ready    (q_req_ready),
    .q_resp_valid   (q_resp_valid),
    .sel            (mem_sel),
    .mem_req_valid  (a_valid),
    .mem_req_ready  (a_ready),
    .mem_resp_valid (a_resp_valid)
  );

  // ---------------------------------------------------------------- L1 data cache
  if (L1_SETS > 0) begin : g_l1
    tcu_l1 #(.LANES(LANES), .SETS(L1_SETS), .DEPTH(NQUAD * NWAVES)) u_l1 (
      .clk           (clk),
      .rst           (rst),
      .up_valid      (a_valid),
      .up_ready      (a_ready),
      .up_we         (q_req_we[mem_sel]),
      .up_wide       (q_req_wide[mem_sel]),
      .up_addr       (q_req_addr[mem_sel]),
      .up_wdata      (q_req_wdata[mem_sel]),
      .up_wmask      (q_req_wmask[mem_sel]),
      .up_resp_valid (a_resp_valid),
      .up_resp_rdata (a_resp_rdata),
      .dn_valid      (mem_req_valid),
      .dn_ready      (mem_req_ready),
      .dn_we         (mem_req_we),
      .dn_wide       (mem_req_wide),
      .dn_addr       (mem_req_addr),
      .dn_wdata      (mem_req_wdata),
      .dn_wmask      (mem_req_wmask),
      .dn_resp_valid (mem_resp_valid),
      .dn_resp_rdata (mem_resp_rdata),
      .hits          (perf_l1_hits),
      .idle          (l1_idle)
    );
  end else begin : g_no_l1
    assign mem_req_valid = a_valid;
    assign a_ready       = mem_req_ready;
    assign mem_req_we    = q_req_we[mem_sel];
    assign mem_req_wide  = q_req_wide[mem_sel];
    assign mem_req_addr  = q_req_addr[mem_sel];
    assign mem_req_wdata = q_req_wdata[mem_sel];
    assign mem_req_wmask = q_req_wmask[mem_sel];
    assign a_resp_valid  = mem_resp_valid;
    assign a_resp_rdata  = mem_resp_rdata;
    assign perf_l1_hits  = 32'd0;
    assign l1_idle       = 1'b1;
  end

  // ---------------------------------------------------------------- status
  always_comb begin
    perf_instret = 32'd0;
    for (int q = 0; q < NQUAD; q++) perf_instret = perf_instret + q_instret[q];
  end

  assign perf_cycles = q_cycles[0];
  // Writes are acknowledged early by the L1, so the CU is done only once
  // they have all reached memory.
  assign busy        = |q_busy || !l1_idle;
  assign done        = &q_done && l1_idle;
endmodule
