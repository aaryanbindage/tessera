// Tessera test chip: one compute unit, on-chip global memory and a Wishbone
// (classic, 32-bit) slave for the host, e.g. the Caravel management SoC.
//
// Byte address map (bits [21:20] select the region; higher bits ignored):
//   0x00_0000  CTRL    W: [0] start, [15:8] waves      R: [0] busy, [1] done
//   0x00_0004  CYCLES  R: cycles of the last launch
//   0x00_0008  INSTRET R: instructions retired
//   0x00_000C  L1HITS  R: L1 read hits
//   0x00_0010  ID      R: "TES1"
//   0x00_0014  CONFIG  R: [7:0] lanes per quadrant, [15:8] waves per CU,
//                         [23:16] quadrants, [31:24] log2(global memory words)
//   0x10_0000  IMEM    W: instruction word (addr / 4)
//   0x20_0000  GMEM    R/W: global memory word (addr / 4), byte enables honoured
//
// The host should touch GMEM only while the CU is idle: the CU has priority
// on the memory, so a host access waits while the CU keeps it busy.
module tessera_tc #(
  parameter int LANES         = 8,
  parameter int NWAVES        = 4,
  parameter int NQUAD         = 1,
  parameter int IMEM_DEPTH    = 256,
  parameter int SCRATCH_WORDS = 1024,
  parameter int L1_SETS       = 0,
  parameter int GMEM_WORDS    = 4096
) (
`ifdef USE_POWER_PINS
  inout  wire         vccd1,      // hardened-macro power pins (unused in RTL)
  inout  wire         vssd1,
`endif
  input  logic        clk,
  input  logic        rst,
  input  logic        wb_stb,
  input  logic        wb_cyc,
  input  logic        wb_we,
  input  logic [3:0]  wb_sel,
  /* verilator lint_off UNUSEDSIGNAL */   // byte offset; word accesses only
  input  logic [31:0] wb_adr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [31:0] wb_dat_i,
  output logic        wb_ack,
  output logic [31:0] wb_dat_o,
  output logic        irq,        // launch finished
  output logic        busy,
  output logic        done
);
  localparam int VW  = LANES * 32;
  localparam int NWW = $clog2(NWAVES * NQUAD + 1);
  localparam int IAW = $clog2(IMEM_DEPTH);

  // ---------------------------------------------------------------- compute unit
  logic             imem_we, start;
  logic [IAW-1:0]   imem_waddr;
  logic [31:0]      imem_wdata;
  logic [NWW-1:0]   num_waves;
  logic             mem_req_valid, mem_req_ready, mem_req_we, mem_req_wide, mem_resp_valid;
  logic [31:0]      mem_req_addr;
  logic [VW-1:0]    mem_req_wdata, mem_resp_rdata;
  logic [LANES-1:0] mem_req_wmask;
  logic [31:0]      perf_cycles, perf_instret, perf_l1_hits;

  tcu_cu #(
    .LANES         (LANES),
    .NWAVES        (NWAVES),
    .NQUAD         (NQUAD),
    .IMEM_DEPTH    (IMEM_DEPTH),
    .SCRATCH_WORDS (SCRATCH_WORDS),
    .L1_SETS       (L1_SETS)
  ) u_cu (.*);

  // ---------------------------------------------------------------- global memory
  logic        h_valid, h_ready;
  logic [3:0]  h_we;
  logic [31:0] h_rdata;

  tcu_gmem #(.LANES(LANES), .WORDS(GMEM_WORDS)) u_gmem (
    .clk        (clk),
    .rst        (rst),
    .req_valid  (mem_req_valid),
    .req_ready  (mem_req_ready),
    .req_we     (mem_req_we),
    .req_wide   (mem_req_wide),
    .req_addr   (mem_req_addr),
    .req_wdata  (mem_req_wdata),
    .req_wmask  (mem_req_wmask),
    .resp_valid (mem_resp_valid),
    .resp_rdata (mem_resp_rdata),
    .h_valid    (h_valid),
    .h_ready    (h_ready),
    .h_we       (h_we),
    .h_addr     ({2'b00, wb_adr[31:2]}),
    .h_wdata    (wb_dat_i),
    .h_rdata    (h_rdata)
  );

  // ---------------------------------------------------------------- Wishbone slave
  localparam logic [1:0] R_REGS = 2'd0, R_IMEM = 2'd1, R_GMEM = 2'd2;

  logic       req, g_wait;   // g_wait: GMEM access granted, data next cycle
  logic [1:0] region;

  assign req     = wb_stb && wb_cyc && !wb_ack;
  assign region  = wb_adr[21:20];
  assign h_valid = req && region == R_GMEM && !g_wait;
  assign h_we    = wb_we ? wb_sel : 4'd0;
  assign irq     = done;

  always_ff @(posedge clk) begin
    if (rst) begin
      wb_ack  <= 1'b0;
      g_wait  <= 1'b0;
      start   <= 1'b0;
      imem_we <= 1'b0;
    end else begin
      wb_ack  <= 1'b0;
      start   <= 1'b0;
      imem_we <= 1'b0;
      if (g_wait) begin
        g_wait   <= 1'b0;
        wb_ack   <= 1'b1;
        wb_dat_o <= wb_we ? 32'd0 : h_rdata;
      end else if (req && region == R_GMEM) begin
        if (h_ready) g_wait <= 1'b1;
      end else if (req) begin
        wb_ack   <= 1'b1;
        wb_dat_o <= 32'd0;
        if (region == R_IMEM && wb_we) begin
          imem_we    <= 1'b1;
          imem_waddr <= wb_adr[2 +: IAW];
          imem_wdata <= wb_dat_i;
        end else if (region == R_REGS) begin
          case (wb_adr[7:2])
            6'd0: begin
              if (wb_we) begin
                start     <= wb_dat_i[0];
                num_waves <= wb_dat_i[8 +: NWW];
              end
              wb_dat_o <= {30'd0, done, busy};
            end
            6'd1: wb_dat_o <= perf_cycles;
            6'd2: wb_dat_o <= perf_instret;
            6'd3: wb_dat_o <= perf_l1_hits;
            6'd4: wb_dat_o <= 32'h54455331;   // "TES1"
            6'd5: wb_dat_o <= {8'($clog2(GMEM_WORDS)), 8'(NQUAD), 8'(NWAVES * NQUAD), 8'(LANES)};
            default: wb_dat_o <= 32'd0;
          endcase
        end
      end
    end
  end
endmodule
