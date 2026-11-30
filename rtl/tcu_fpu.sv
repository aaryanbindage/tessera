// Single-lane IEEE-754 binary32 helpers for the vector ALU: min, max,
// compares and int32 conversions. Combinational; one cycle in the VALU.
// The fused multiply-add (and FADD/FSUB/FMUL) is the pipelined tcu_fma.
module tcu_fpu (
  input  logic [31:0] a,
  input  logic [31:0] b,
  output logic [31:0] min_y,
  output logic [31:0] max_y,
  output logic        lt,       // a < b, false if either is NaN
  output logic        eq,       // a == b, +0 == -0, false if either is NaN
  output logic [31:0] cvt_if_y, // signed int32 a -> float
  output logic [31:0] cvt_fi_y  // float a -> int32, truncating, saturating
);
  localparam logic [31:0] QNAN = 32'h7FC00000;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_nan(input logic [31:0] x);
    return (x[30:23] == 8'hFF) && (x[22:0] != 23'd0);
  endfunction

  function automatic logic is_inf(input logic [31:0] x);
    return (x[30:23] == 8'hFF) && (x[22:0] == 23'd0);
  endfunction

  function automatic logic is_zero(input logic [31:0] x);
    return x[30:0] == 31'd0;
  endfunction

  /* verilator lint_on UNUSEDSIGNAL */

  // Numeric a < b for non-NaN inputs, with -0 below +0.
  function automatic logic less(input logic [31:0] x, input logic [31:0] y);
    if (x[31] != y[31]) return x[31];
    if (x[31])          return x[30:0] > y[30:0];
    return x[30:0] < y[30:0];
  endfunction

  // ---------------------------------------------------------------- compare, min, max
  always_comb begin
    if (is_nan(a) || is_nan(b)) begin
      lt    = 1'b0;
      eq    = 1'b0;
      min_y = QNAN;
      max_y = QNAN;
    end else begin
      lt    = !(is_zero(a) && is_zero(b)) && less(a, b);
      eq    = (a == b) || (is_zero(a) && is_zero(b));
      min_y = (less(a, b) || a == b) ? a : b;
      max_y = (less(a, b) || a == b) ? b : a;
    end
  end

  // ---------------------------------------------------------------- int32 -> float
  always_comb begin : int_to_float
    logic [31:0] mag;
    logic [24:0] mant;
    logic        guard, sticky, inc;
    int          p, r, expf;

    mag = a[31] ? -a : a;
    {mant, guard, sticky, inc} = '0;
    {p, r, expf} = '0;
    if (a == 32'd0) begin
      cvt_if_y = 32'd0;
    end else begin
      p = 0;
      for (int i = 0; i < 32; i++) if (mag[i]) p = i;
      if (p <= 23) begin
        mant   = 25'(mag << (23 - p));
        guard  = 1'b0;
        sticky = 1'b0;
      end else begin
        r      = p - 23;
        mant   = 25'(mag >> r);
        guard  = mag[r-1];
        sticky = |(mag & ((32'd1 << (r - 1)) - 32'd1));
      end
      inc  = guard & (sticky | mant[0]);
      mant = mant + 25'(inc);
      expf = p + 127;
      if (mant[24]) begin
        mant = mant >> 1;
        expf = expf + 1;
      end
      cvt_if_y = {a[31], expf[7:0], mant[22:0]};
    end
  end

  // ---------------------------------------------------------------- float -> int32
  always_comb begin : float_to_int
    logic [23:0] m;
    logic [31:0] t;
    int          e;

    m = {a[30:23] != 8'd0, a[22:0]};
    e = int'(a[30:23]) - 127;
    t = 32'd0;
    if (is_nan(a)) begin
      cvt_fi_y = 32'd0;
    end else if (e < 0) begin
      cvt_fi_y = 32'd0;
    end else if (e >= 31) begin
      cvt_fi_y = a[31] ? 32'h80000000 : 32'h7FFFFFFF;  // also covers infinity
    end else begin
      t = (e >= 23) ? (32'(m) << (e - 23)) : (32'(m) >> (23 - e));
      cvt_fi_y = a[31] ? -t : t;
    end
  end
endmodule
