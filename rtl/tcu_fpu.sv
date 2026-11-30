// Single-lane IEEE-754 binary32 unit for the vector ALU.
//
// The fused multiply-add computes round(a * b + c) with one rounding,
// round-to-nearest-even, full subnormal support and default-NaN results
// (0x7FC00000). FADD, FSUB and FMUL are issued as FMAs, so all three share
// the same datapath and are exactly rounded:
//   fadd a, b = fma(a, 1.0, b)     fmul a, b = fma(a, b, -0.0)
//
// Datapath (finite operands): normalise a and b, form the exact 48-bit
// product, align c against it in a 77-bit window, add or subtract, then
// normalise and round. Bits that fall outside the window are folded into a
// sticky bit; the window is wide enough that this never happens when the
// operands can cancel. Combinational here; a production lane pipelines it
// into 4 stages.
module tcu_fpu (
  input  logic [31:0] a,
  input  logic [31:0] b,
  input  logic [31:0] c,
  output logic [31:0] fma_y,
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

  // ---------------------------------------------------------------- fused multiply-add
  always_comb begin : fma
    logic        sa, sb, sc, sp, rsign, guard, sticky, inc, lost;
    logic [23:0] ma, mb, mc;
    logic [47:0] mp;
    logic [76:0] pw, cw, cfull, mag;
    logic [24:0] mant;
    int          la, lb, lc, ep, k, s, elsb, msb, emsb, ulp, r, expf;

    sa = a[31];
    sb = b[31];
    sc = c[31];
    sp = sa ^ sb;
    fma_y = 32'd0;
    {ma, mb, mc, mp, pw, cw, cfull, mag, mant} = '0;
    {rsign, guard, sticky, inc, lost} = '0;
    {la, lb, lc, ep, k, s, elsb, msb, emsb, ulp, r, expf} = '0;

    if (is_nan(a) || is_nan(b) || is_nan(c)) begin
      fma_y = QNAN;
    end else if ((is_inf(a) || is_inf(b)) && (is_zero(a) || is_zero(b))) begin
      fma_y = QNAN;
    end else if (is_inf(a) || is_inf(b)) begin
      fma_y = (is_inf(c) && sc != sp) ? QNAN : {sp, 8'hFF, 23'd0};
    end else if (is_inf(c)) begin
      fma_y = c;
    end else if (is_zero(a) || is_zero(b)) begin
      fma_y = is_zero(c) ? {sp & sc, 31'd0} : c;
    end else begin
      // Unpack. lX is the exponent of the significand's LSB.
      ma = {a[30:23] != 8'd0, a[22:0]};
      mb = {b[30:23] != 8'd0, b[22:0]};
      mc = {c[30:23] != 8'd0, c[22:0]};
      la = ((a[30:23] == 8'd0) ? 1 : int'(a[30:23])) - 150;
      lb = ((b[30:23] == 8'd0) ? 1 : int'(b[30:23])) - 150;
      lc = ((c[30:23] == 8'd0) ? 1 : int'(c[30:23])) - 150;

      // Normalise subnormal multiplicands so the product's MSB is bit 46 or 47.
      for (int i = 0; i < 23; i++) begin
        if (!ma[23]) begin ma = ma << 1; la = la - 1; end
        if (!mb[23]) begin mb = mb << 1; lb = lb - 1; end
      end

      mp = ma * mb;
      ep = la + lb;

      // Window: product at bits [49:2]; c's LSB lands at bit 2 + k.
      k     = lc - ep;
      pw    = {27'd0, mp, 2'b00};
      elsb  = ep - 2;
      cfull = {1'b0, mc, 52'd0};
      if (is_zero(c)) begin
        cw = '0;
      end else if (k > 50) begin
        // c dominates: the product is below c's guard bits and only matters as sticky.
        cw   = cfull;
        pw   = 77'd1;
        elsb = lc - 52;
      end else begin
        s = 50 - k;
        if (s >= 77) begin
          cw = 77'd1;
        end else begin
          cw    = cfull >> s;
          lost  = |(cfull & ((77'd1 << s) - 77'd1));
          cw[0] = cw[0] | lost;
        end
      end

      if (sp == sc || is_zero(c)) begin
        mag   = pw + cw;
        rsign = sp;
      end else if (pw >= cw) begin
        mag   = pw - cw;
        rsign = sp;
      end else begin
        mag   = cw - pw;
        rsign = sc;
      end

      if (mag == 77'd0) begin
        fma_y = 32'd0;  // exact cancellation is +0 under round-to-nearest
      end else begin
        msb = 0;
        for (int i = 0; i < 77; i++) if (mag[i]) msb = i;
        emsb = elsb + msb;
        ulp  = (emsb - 23 > -149) ? emsb - 23 : -149;
        r    = ulp - elsb;

        if (r <= 0) begin
          mant   = 25'(mag << (-r));
          guard  = 1'b0;
          sticky = 1'b0;
        end else if (r > 77) begin
          mant   = 25'd0;
          guard  = 1'b0;
          sticky = 1'b1;
        end else begin
          mant   = 25'(mag >> r);
          guard  = mag[r-1];
          sticky = |(mag & ((77'd1 << (r - 1)) - 77'd1));
        end

        inc  = guard & (sticky | mant[0]);
        mant = mant + 25'(inc);
        if (mant[24]) begin
          mant = mant >> 1;
          ulp  = ulp + 1;
        end
        expf = mant[23] ? ulp + 150 : 0;
        if (expf >= 255) fma_y = {rsign, 8'hFF, 23'd0};
        else             fma_y = {rsign, expf[7:0], mant[22:0]};
      end
    end
  end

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
