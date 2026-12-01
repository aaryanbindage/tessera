// Pipelined IEEE-754 binary32 fused multiply-add, one lane.
//
// y = round(a * b + c) with one rounding, round-to-nearest-even, full
// subnormal support and default-NaN results (0x7FC00000). FADD, FSUB and FMUL
// are issued as FMAs:  fadd a, b = fma(a, 1.0, b)   fmul a, b = fma(a, b, -0.0)
//
// Fully pipelined, latency 7: operands presented in cycle t give y in cycle t+7.
//   stage 1  operand registers
//   stage 2  special cases, unpack, normalise subnormal multiplicands
//   stage 3  24x24 multiply; in parallel, align c in the 77-bit window
//   stage 4  add / subtract                              -> magnitude, sign
//   stage 5  leading-zero count, shift amount
//   stage 6  normalising shift                           -> mant, guard, sticky
//   stage 7  round to nearest even, pack                 -> y register
// Leading-zero counts use a log-depth tree (lzc128), not a priority loop.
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

  // Leading zeros of x, by halving: each step tests whether the top 2^k bits
  // of what is left are zero and shifts them out. 127 for x == 0.
  function automatic logic [6:0] lzc128(input logic [127:0] x);
    logic [127:0] v;
    logic [6:0]   n;
    v = x;
    n = '0;
    for (int k = 6; k >= 0; k--) begin
      if ((v & ~({128{1'b1}} >> (1 << k))) == '0) begin
        n[k] = 1'b1;
        v    = v << (1 << k);
      end
    end
    return n;
  endfunction

  // Results that bypass the arithmetic (NaN, infinity, zero operands) ride
  // down the pipeline as `spec` with their final value.

  // ---------------------------------------------------------------- stage 1
  logic [31:0] a1, b1, c1;

  always_ff @(posedge clk) begin
    a1 <= a;
    b1 <= b;
    c1 <= c;
  end

  // ---------------------------------------------------------------- stage 2: unpack
  logic        spec2_d, sp2_d, cz2_d;
  logic [31:0] spec_y2_d;
  logic [23:0] ma2_d, mb2_d;
  logic [10:0] ep2_d, lc2_d;   // exponents of the product's and c's LSBs

  always_comb begin : unpack
    logic [23:0] ma, mb;
    logic [6:0]  za, zb;
    int          la, lb;
    ma = {a1[30:23] != 8'd0, a1[22:0]};
    mb = {b1[30:23] != 8'd0, b1[22:0]};
    la = ((a1[30:23] == 8'd0) ? 1 : int'(a1[30:23])) - 150;
    lb = ((b1[30:23] == 8'd0) ? 1 : int'(b1[30:23])) - 150;
    // Normalise subnormal multiplicands so the product's MSB is bit 46 or 47.
    // (A zero operand is a special case; its garbage here is never used.)
    za = lzc128({ma, 104'd0});
    zb = lzc128({mb, 104'd0});
    ma = ma << za;
    mb = mb << zb;
    la = la - int'(za);
    lb = lb - int'(zb);
    ma2_d = ma;
    mb2_d = mb;
    ep2_d = 11'(la + lb);
    lc2_d = 11'(((c1[30:23] == 8'd0) ? 1 : int'(c1[30:23])) - 150);
    sp2_d = a1[31] ^ b1[31];
    cz2_d = is_zero(c1);

    spec2_d   = 1'b1;
    spec_y2_d = 32'd0;
    if (is_nan(a1) || is_nan(b1) || is_nan(c1))
      spec_y2_d = QNAN;
    else if ((is_inf(a1) || is_inf(b1)) && (is_zero(a1) || is_zero(b1)))
      spec_y2_d = QNAN;
    else if (is_inf(a1) || is_inf(b1))
      spec_y2_d = (is_inf(c1) && c1[31] != sp2_d) ? QNAN : {sp2_d, 8'hFF, 23'd0};
    else if (is_inf(c1))
      spec_y2_d = c1;
    else if (is_zero(a1) || is_zero(b1))
      spec_y2_d = is_zero(c1) ? {sp2_d & c1[31], 31'd0} : c1;
    else
      spec2_d = 1'b0;
  end

  logic        spec2, sp2, cz2;
  logic [31:0] spec_y2, c2;
  logic [23:0] ma2, mb2;
  logic [10:0] ep2, lc2;

  always_ff @(posedge clk) begin
    {spec2, sp2, cz2, spec_y2, ma2, mb2, ep2, lc2} <=
      {spec2_d, sp2_d, cz2_d, spec_y2_d, ma2_d, mb2_d, ep2_d, lc2_d};
    c2 <= c1;
  end

  // ---------------------------------------------------------------- stage 3: multiply, align
  logic [47:0] mp3_d;
  logic [76:0] cw3_d;
  logic        csup3_d;         // c dominates: the product only matters as sticky
  logic [10:0] elsb3_d;         // exponent of window bit 0, in [-346, 206]

  always_comb begin : mul_align
    logic [76:0] cfull;
    int          ep, lc, k, s;
    mp3_d   = ma2 * mb2;
    ep      = int'($signed(ep2));
    lc      = int'($signed(lc2));
    k       = lc - ep;
    cfull   = {1'b0, c2[30:23] != 8'd0, c2[22:0], 52'd0};
    csup3_d = 1'b0;
    elsb3_d = 11'(ep - 2);
    cw3_d   = '0;
    s       = 50 - k;
    if (cz2) begin
      cw3_d = '0;
    end else if (k > 50) begin
      cw3_d   = cfull;
      csup3_d = 1'b1;
      elsb3_d = 11'(lc - 52);
    end else if (s >= 77) begin
      cw3_d = 77'd1;
    end else begin
      cw3_d    = cfull >> s;
      cw3_d[0] = cw3_d[0] | (|(cfull & ((77'd1 << s) - 77'd1)));
    end
  end

  logic        spec3, sp3, sc3, cz3, csup3;
  logic [31:0] spec_y3;
  logic [47:0] mp3;
  logic [76:0] cw3;
  logic [10:0] elsb3;

  always_ff @(posedge clk)
    {spec3, sp3, sc3, cz3, csup3, spec_y3, mp3, cw3, elsb3} <=
      {spec2, sp2, c2[31], cz2, csup3_d, spec_y2, mp3_d, cw3_d, elsb3_d};

  // ---------------------------------------------------------------- stage 4: add
  logic [76:0] mag4_d;
  logic        rsign4_d;

  always_comb begin : add
    logic [76:0] pw;
    pw = csup3 ? 77'd1 : {27'd0, mp3, 2'b00};
    if (sp3 == sc3 || cz3) begin
      mag4_d   = pw + cw3;
      rsign4_d = sp3;
    end else if (pw >= cw3) begin
      mag4_d   = pw - cw3;
      rsign4_d = sp3;
    end else begin
      mag4_d   = cw3 - pw;
      rsign4_d = sc3;
    end
  end

  logic        spec4, rsign4;
  logic [31:0] spec_y4;
  logic [76:0] mag4;
  logic [10:0] elsb4;

  always_ff @(posedge clk)
    {spec4, rsign4, spec_y4, mag4, elsb4} <= {spec3, rsign4_d, spec_y3, mag4_d, elsb3};

  // ---------------------------------------------------------------- stage 5: count
  logic [10:0] r5_d, ulp5_d;    // right-shift amount (may be negative); exponent of mant bit 0

  always_comb begin : count
    int elsb, emsb, ulp;
    elsb   = int'($signed(elsb4));
    emsb   = elsb + 76 - int'(lzc128({mag4, 51'd0}));
    ulp    = (emsb - 23 > -149) ? emsb - 23 : -149;
    r5_d   = 11'(ulp - elsb);
    ulp5_d = 11'(ulp);
  end

  logic        spec5, zero5, rsign5;
  logic [31:0] spec_y5;
  logic [76:0] mag5;
  logic [10:0] r5, ulp5;

  always_ff @(posedge clk)
    {spec5, zero5, rsign5, spec_y5, mag5, r5, ulp5} <=
      {spec4, mag4 == 77'd0, rsign4, spec_y4, mag4, r5_d, ulp5_d};

  // ---------------------------------------------------------------- stage 6: shift
  logic [24:0] mant6_d;
  logic        guard6_d, sticky6_d;

  always_comb begin : shift
    int r;
    r         = int'($signed(r5));
    mant6_d   = '0;
    guard6_d  = 1'b0;
    sticky6_d = 1'b0;
    if (r <= 0) begin
      mant6_d = 25'(mag5 << (-r));
    end else if (r > 77) begin
      sticky6_d = 1'b1;
    end else begin
      mant6_d   = 25'(mag5 >> r);
      guard6_d  = mag5[r-1];
      sticky6_d = |(mag5 & ((77'd1 << (r - 1)) - 77'd1));
    end
  end

  logic        spec6, zero6, rsign6, guard6, sticky6;
  logic [31:0] spec_y6;
  logic [24:0] mant6;
  logic [10:0] ulp6;

  always_ff @(posedge clk)
    {spec6, zero6, rsign6, guard6, sticky6, spec_y6, mant6, ulp6} <=
      {spec5, zero5, rsign5, guard6_d, sticky6_d, spec_y5, mant6_d, ulp5};

  // ---------------------------------------------------------------- stage 7: round
  logic [31:0] y_d;

  always_comb begin : round
    logic [24:0] mant;
    int          ulp, expf;
    mant = mant6 + 25'(guard6 & (sticky6 | mant6[0]));
    ulp  = int'($signed(ulp6));
    if (mant[24]) begin
      mant = mant >> 1;
      ulp  = ulp + 1;
    end
    expf = mant[23] ? ulp + 150 : 0;
    if (spec6)            y_d = spec_y6;
    else if (zero6)       y_d = 32'd0;   // exact cancellation is +0 under round-to-nearest
    else if (expf >= 255) y_d = {rsign6, 8'hFF, 23'd0};
    else                  y_d = {rsign6, expf[7:0], mant[22:0]};
  end

  always_ff @(posedge clk) y <= y_d;
endmodule
