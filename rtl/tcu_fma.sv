// Pipelined IEEE-754 binary32 fused multiply-add, one lane.
//
// y = round(a * b + c) with one rounding, round-to-nearest-even, full
// subnormal support and default-NaN results (0x7FC00000). FADD, FSUB and FMUL
// are issued as FMAs:  fadd a, b = fma(a, 1.0, b)   fmul a, b = fma(a, b, -0.0)
//
// Fully pipelined, latency 3: operands presented in cycle t give y in cycle t+3.
//   stage 1  operand registers
//   stage 2  special cases, unpack, 24x24 multiply, align c in a 77-bit
//            window, add/subtract                            -> mag, elsb, sign
//   stage 3  leading-one detect, normalise, round            -> y register
//
// Alignment: the product sits at bits [49:2] of the window. Bits of c that
// fall below the window are folded into a sticky bit; when c is more than 50
// bits above the product, the product only matters as sticky. Neither case
// can cancel, so the window is exact wherever cancellation is possible.
module tcu_fma (
  input  logic        clk,
  input  logic [31:0] a,
  input  logic [31:0] b,
  input  logic [31:0] c,
  output logic [31:0] y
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

  // ---------------------------------------------------------------- stage 1
  logic [31:0] a1, b1, c1;

  always_ff @(posedge clk) begin
    a1 <= a;
    b1 <= b;
    c1 <= c;
  end

  // ---------------------------------------------------------------- stage 2
  logic        spec2_d, rsign2_d;
  logic [31:0] spec_y2_d;
  logic [76:0] mag2_d;
  logic [10:0] elsb2_d;   // exponent of mag bit 0, in [-346, 206]

  always_comb begin : align_add
    logic        sa, sb, sc, sp, lost;
    logic [23:0] ma, mb, mc;
    logic [47:0] mp;
    logic [76:0] pw, cw, cfull;
    /* verilator lint_off UNUSEDSIGNAL */
    int          la, lb, lc, ep, k, s, elsb;  // elsb fits in 11 bits
    /* verilator lint_on UNUSEDSIGNAL */

    sa = a1[31];
    sb = b1[31];
    sc = c1[31];
    sp = sa ^ sb;
    {ma, mb, mc, mp, pw, cw, cfull, lost} = '0;
    {la, lb, lc, ep, k, s, elsb} = '0;
    spec2_d   = 1'b1;
    spec_y2_d = 32'd0;
    rsign2_d  = 1'b0;
    mag2_d    = '0;

    if (is_nan(a1) || is_nan(b1) || is_nan(c1)) begin
      spec_y2_d = QNAN;
    end else if ((is_inf(a1) || is_inf(b1)) && (is_zero(a1) || is_zero(b1))) begin
      spec_y2_d = QNAN;
    end else if (is_inf(a1) || is_inf(b1)) begin
      spec_y2_d = (is_inf(c1) && sc != sp) ? QNAN : {sp, 8'hFF, 23'd0};
    end else if (is_inf(c1)) begin
      spec_y2_d = c1;
    end else if (is_zero(a1) || is_zero(b1)) begin
      spec_y2_d = is_zero(c1) ? {sp & sc, 31'd0} : c1;
    end else begin
      spec2_d = 1'b0;

      // Unpack. lX is the exponent of the significand's LSB.
      ma = {a1[30:23] != 8'd0, a1[22:0]};
      mb = {b1[30:23] != 8'd0, b1[22:0]};
      mc = {c1[30:23] != 8'd0, c1[22:0]};
      la = ((a1[30:23] == 8'd0) ? 1 : int'(a1[30:23])) - 150;
      lb = ((b1[30:23] == 8'd0) ? 1 : int'(b1[30:23])) - 150;
      lc = ((c1[30:23] == 8'd0) ? 1 : int'(c1[30:23])) - 150;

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
      if (is_zero(c1)) begin
        cw = '0;
      end else if (k > 50) begin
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

      if (sp == sc || is_zero(c1)) begin
        mag2_d   = pw + cw;
        rsign2_d = sp;
      end else if (pw >= cw) begin
        mag2_d   = pw - cw;
        rsign2_d = sp;
      end else begin
        mag2_d   = cw - pw;
        rsign2_d = sc;
      end
    end
    elsb2_d = 11'(elsb);
  end

  logic        spec2, rsign2;
  logic [31:0] spec_y2;
  logic [76:0] mag2;
  logic [10:0] elsb2;

  always_ff @(posedge clk) begin
    spec2   <= spec2_d;
    spec_y2 <= spec_y2_d;
    rsign2  <= rsign2_d;
    mag2    <= mag2_d;
    elsb2   <= elsb2_d;
  end

  // ---------------------------------------------------------------- stage 3
  logic [31:0] y_d;

  always_comb begin : normalise_round
    logic        guard, sticky, inc;
    logic [24:0] mant;
    int          elsb, msb, emsb, ulp, r, expf;

    {guard, sticky, inc, mant} = '0;
    elsb = int'($signed(elsb2));
    {msb, emsb, ulp, r, expf} = '0;

    if (spec2) begin
      y_d = spec_y2;
    end else if (mag2 == 77'd0) begin
      y_d = 32'd0;  // exact cancellation is +0 under round-to-nearest
    end else begin
      for (int i = 0; i < 77; i++) if (mag2[i]) msb = i;
      emsb = elsb + msb;
      ulp  = (emsb - 23 > -149) ? emsb - 23 : -149;
      r    = ulp - elsb;

      if (r <= 0) begin
        mant = 25'(mag2 << (-r));
      end else if (r > 77) begin
        sticky = 1'b1;
      end else begin
        mant   = 25'(mag2 >> r);
        guard  = mag2[r-1];
        sticky = |(mag2 & ((77'd1 << (r - 1)) - 77'd1));
      end

      inc  = guard & (sticky | mant[0]);
      mant = mant + 25'(inc);
      if (mant[24]) begin
        mant = mant >> 1;
        ulp  = ulp + 1;
      end
      expf = mant[23] ? ulp + 150 : 0;
      if (expf >= 255) y_d = {rsign2, 8'hFF, 23'd0};
      else             y_d = {rsign2, expf[7:0], mant[22:0]};
    end
  end

  always_ff @(posedge clk) y <= y_d;
endmodule
