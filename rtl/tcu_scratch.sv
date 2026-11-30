// Tile scratch: LANES single-port SRAM banks, word-interleaved.
// Word address w lives in bank (w mod LANES), row (w / LANES), so any unit-stride
// access of LANES consecutive words touches every bank exactly once and completes
// in one cycle at any alignment. A rotation network maps lanes to banks.
// Reads are synchronous: rdata is valid the cycle after req.
module tcu_scratch #(
  parameter int LANES = 8,
  parameter int WORDS = 1024
) (
  input  logic                clk,
  input  logic                req,
  input  logic                we,
  input  logic [31:0]         addr,   // word address of lane 0
  input  logic [LANES*32-1:0] wdata,
  input  logic [LANES-1:0]    wmask,
  output logic [LANES*32-1:0] rdata
);
  localparam int LG   = $clog2(LANES);
  localparam int ROWS = WORDS / LANES;
  localparam int RW   = $clog2(ROWS);

  logic [LANES*32-1:0] bank_q;
  logic [LG-1:0]       rot_q;

  for (genvar g = 0; g < LANES; g++) begin : g_bank
    localparam logic [LG-1:0] BANK = g;
    logic [31:0]   mem [0:ROWS-1];
    logic [31:0]   q;
    logic [LG-1:0] lane;    // lane that maps onto this bank
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]   waddr;   // word address this bank serves; only the row bits are used
    /* verilator lint_on UNUSEDSIGNAL */

    assign lane  = BANK - addr[LG-1:0];
    assign waddr = addr + 32'(lane);

    always_ff @(posedge clk) begin
      if (req) begin
        if (we && wmask[lane])
          mem[waddr[LG +: RW]] <= wdata[32*lane +: 32];
        q <= mem[waddr[LG +: RW]];
      end
    end

    assign bank_q[32*g +: 32] = q;
  end

  always_ff @(posedge clk)
    if (req) rot_q <= addr[LG-1:0];

  // Undo the rotation: lane i was served by bank (rot + i) mod LANES.
  always_comb begin : unrotate
    logic [LG-1:0] bk;
    for (int i = 0; i < LANES; i++) begin
      bk = rot_q + i[LG-1:0];
      rdata[32*i +: 32] = bank_q[32*bk +: 32];
    end
  end
endmodule
