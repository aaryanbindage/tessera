// Vector FMA unit: one pipelined tcu_fma per lane, latency 7, accepts one
// instruction per cycle. Executes VFADD, VFSUB, VFMUL and VFMA by choosing
// the FMA operands; a tag (the destination wave, register and lane mask)
// travels alongside each instruction and comes back with its result.
module tcu_fmau #(
  parameter int LANES = 8,
  parameter int TAGW  = 8
) (
  input  logic                clk,
  input  logic                rst,
  input  logic                start,
  input  logic [5:0]          op,
  input  logic [LANES*32-1:0] a,          // va
  input  logic [LANES*32-1:0] b,          // vb
  input  logic [LANES*32-1:0] c,          // old vd, the VFMA addend
  input  logic [TAGW-1:0]     tag,
  output logic                busy,       // instructions in flight
  output logic                done,
  output logic [TAGW-1:0]     done_tag,
  output logic [LANES*32-1:0] y
);
  `include "tcu_defs.svh"

  localparam int          LAT         = 7;   // tcu_fma latency
  localparam logic [31:0] FP_ONE      = 32'h3F800000;
  localparam logic [31:0] FP_NEG_ZERO = 32'h80000000;

  for (genvar i = 0; i < LANES; i++) begin : g_lane
    logic [31:0] ai, bi, ci, fb, fc;

    assign ai = a[32*i +: 32];
    assign bi = b[32*i +: 32];
    assign ci = c[32*i +: 32];
    assign fb = (op == OP_VFADD || op == OP_VFSUB) ? FP_ONE : bi;
    assign fc = (op == OP_VFMA)  ? ci :
                (op == OP_VFMUL) ? FP_NEG_ZERO :
                (op == OP_VFSUB) ? (bi ^ 32'h80000000) : bi;

    tcu_fma u_fma (.clk(clk), .a(ai), .b(fb), .c(fc), .y(y[32*i +: 32]));
  end

  logic [LAT-1:0]  vld;
  logic [TAGW-1:0] tags [0:LAT-1];

  always_ff @(posedge clk) begin
    if (rst) vld <= '0;
    else     vld <= {vld[LAT-2:0], start};
    tags[0] <= tag;
    for (int s = 1; s < LAT; s++) tags[s] <= tags[s-1];
  end

  assign done     = vld[LAT-1];
  assign done_tag = tags[LAT-1];
  assign busy     = |vld;
endmodule
