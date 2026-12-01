// On-chip global memory for the test chip: LANES banks of single-port SRAM,
// word-interleaved (word a lives in bank a % LANES, row a / LANES). A wide
// access of LANES consecutive words from any start address touches every
// bank exactly once, so the CU gets one access per cycle with no conflicts.
//
// CU port: always ready, responses one cycle later, in order (stores are
// acknowledged too). Host port: one word per access with byte enables, used
// only in cycles where the CU makes no request, data one cycle after the
// grant. Addresses wrap at WORDS.
module tcu_gmem #(
  parameter int LANES = 8,
  parameter int WORDS = 4096          // power of two, multiple of LANES
) (
  input  logic                clk,
  input  logic                rst,
  // compute unit
  input  logic                req_valid,
  output logic                req_ready,
  input  logic                req_we,
  input  logic                req_wide,
  input  logic [31:0]         req_addr,
  input  logic [LANES*32-1:0] req_wdata,
  input  logic [LANES-1:0]    req_wmask,
  output logic                resp_valid,
  output logic [LANES*32-1:0] resp_rdata,
  // host
  input  logic                h_valid,
  output logic                h_ready,   // granted this cycle
  input  logic [3:0]          h_we,      // byte enables; zero = read
  /* verilator lint_off UNUSEDSIGNAL */   // addresses wrap at WORDS
  input  logic [31:0]         h_addr,    // word address
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [31:0]         h_wdata,
  output logic [31:0]         h_rdata    // valid the cycle after h_ready for a read
);
  localparam int LG = $clog2(LANES);
  localparam int RW = $clog2(WORDS / LANES);

  logic              b_en [0:LANES-1];
  logic [3:0]        b_we [0:LANES-1];
  logic [RW-1:0]     b_addr [0:LANES-1];
  logic [31:0]       b_di [0:LANES-1];
  logic [31:0]       b_do [0:LANES-1];

  for (genvar i = 0; i < LANES; i++) begin : g_bank
    tcu_sram #(.WORDS(WORDS / LANES)) u_bank (
      .clk  (clk),
      .en   (b_en[i]),
      .we   (b_we[i]),
      .addr (b_addr[i]),
      .di   (b_di[i]),
      .dout (b_do[i])
    );
  end

  assign req_ready = 1'b1;
  assign h_ready   = h_valid && !req_valid;

  /* verilator lint_off UNUSEDSIGNAL */   // wa: only the row bits are used
  always_comb begin
    for (int i = 0; i < LANES; i++) begin
      logic [LG-1:0] j;
      logic [31:0]   wa;
      j         = LG'(i) - req_addr[LG-1:0];   // lane that maps to bank i
      wa        = req_addr + 32'(j);
      b_en[i]   = 1'b0;
      b_we[i]   = 4'd0;
      b_addr[i] = wa[LG +: RW];
      b_di[i]   = req_wdata[32*j +: 32];
      if (req_valid) begin
        b_en[i] = req_wide || j == '0;
        b_we[i] = {4{req_we && req_wmask[j]}};
      end else if (h_valid && h_addr[LG-1:0] == LG'(i)) begin
        b_en[i]   = 1'b1;
        b_we[i]   = h_we;
        b_addr[i] = h_addr[LG +: RW];
        b_di[i]   = h_wdata;
      end
    end
  end
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------------------------------------------------------- read data
  logic          r_we, r_wide;
  logic [LG-1:0] r_lo, h_bank;

  always_ff @(posedge clk) begin
    if (rst) resp_valid <= 1'b0;
    else     resp_valid <= req_valid;
    r_we   <= req_we;
    r_wide <= req_wide;
    r_lo   <= req_addr[LG-1:0];
    h_bank <= h_addr[LG-1:0];
  end

  always_comb begin
    for (int j = 0; j < LANES; j++) begin
      logic [LG-1:0] bk;
      bk = r_lo + LG'(j);
      resp_rdata[32*j +: 32] = (!r_we && (r_wide || j == 0)) ? b_do[bk] : 32'd0;
    end
    h_rdata = b_do[h_bank];
  end
endmodule
