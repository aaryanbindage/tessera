// Matrix unit: C[4x4 int32] += A[4x8 int8] x B[8x4 int8].
// One output row per cycle (32 int8 MACs/cycle), 4 cycles per MMA.
//
// Operand layout (8 lanes x 32 bits = 256 bits per vector register):
//   A row r    = a[64*r +: 64], byte k at bit 8*k   (lanes 2r, 2r+1)
//   B column c = b[64*c +: 64], byte k at bit 8*k   (lanes 2c, 2c+1)
//   C[r][c]    = word r*4+c of {c_hi, c_lo}
module tcu_mxu (
  input  logic         clk,
  input  logic         rst,
  input  logic         start,
  input  logic [255:0] a,
  input  logic [255:0] b,
  input  logic [255:0] c_lo,   // C rows 0-1
  input  logic [255:0] c_hi,   // C rows 2-3
  output logic         busy,
  output logic         done,   // one-cycle pulse; d_lo/d_hi valid while high
  output logic [255:0] d_lo,
  output logic [255:0] d_hi
);
  logic [255:0] a_q, b_q;
  logic [511:0] acc;
  logic [1:0]   row;

  function automatic logic [31:0] dot8(input logic [63:0] x, input logic [63:0] w);
    logic signed [31:0] s;
    s = 32'sd0;
    for (int k = 0; k < 8; k++)
      s = s + $signed(x[8*k +: 8]) * $signed(w[8*k +: 8]);
    return s;
  endfunction

  always_ff @(posedge clk) begin
    done <= 1'b0;
    if (rst) begin
      busy <= 1'b0;
      row  <= 2'd0;
    end else if (start && !busy) begin
      a_q  <= a;
      b_q  <= b;
      acc  <= {c_hi, c_lo};
      row  <= 2'd0;
      busy <= 1'b1;
    end else if (busy) begin
      for (int c = 0; c < 4; c++)
        acc[32*(4*row + c) +: 32] <= acc[32*(4*row + c) +: 32] + dot8(a_q[64*row +: 64], b_q[64*c +: 64]);
      row <= row + 2'd1;
      if (row == 2'd3) begin
        busy <= 1'b0;
        done <= 1'b1;
      end
    end
  end

  assign d_lo = acc[255:0];
  assign d_hi = acc[511:256];
endmodule
