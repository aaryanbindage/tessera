// Matrix unit for one 8-lane group. One output row per cycle, 4 cycles per MMA.
//
//   kind 0 (int8):  C[4x4 int32] += A[4x8 int8] x B[8x4 int8]      wrapping
//   kind 1 (fp16):  C[4x4 fp32]   = C + A[4x4 fp16] x B[4x4 fp16]
//   kind 2 (bf16):  C[4x4 fp32]   = C + A[4x4 bf16] x B[4x4 bf16]
//   kind 3 (e4m3):  C[4x4 fp32]   = C + A[4x8 fp8]  x B[8x4 fp8]     OCP FP8, no inf
//   kind 4 (e5m2):  C[4x4 fp32]   = C + A[4x8 fp8]  x B[8x4 fp8]     OCP FP8, IEEE-style
//   kind 5 (e2m1):  C[4x4 fp32]   = C + A[4x16 fp4] x B[16x4 fp4]    OCP FP4, all finite
//   kinds 6, 7 are reserved and behave as int8
//
// FP modes are exact dot products with one rounding: every product and the
// sum with C are computed exactly in a wide fixed-point (Kulisch) accumulator,
// then rounded once to binary32, nearest-even, with subnormals. NaN inputs,
// inf x 0 and inf - inf give the default NaN 0x7FC00000; an exact zero sum is
// +0. The accumulator spans every product and C exactly: its LSB is 2^-266
// (smallest bf16 product) and it holds sums up to 2^525.
//
// Operand layout (8 lanes x 32 bits = 256 bits per vector register):
//   A row r    = a[64*r +: 64]: element k at bit w*k for w-bit elements
//   B column c = b[64*c +: 64]: same packing
//   C[r][c]    = word r*4+c of {c_hi, c_lo}
module tcu_mxu (
  input  logic         clk,
  input  logic         rst,
  input  logic         start,
  input  logic [2:0]   kind,
  input  logic [255:0] a,
  input  logic [255:0] b,
  input  logic [255:0] c_lo,   // C rows 0-1
  input  logic [255:0] c_hi,   // C rows 2-3
  output logic         busy,
  output logic         done,   // one-cycle pulse; d_lo/d_hi valid while high
  output logic [255:0] d_lo,
  output logic [255:0] d_hi
);
  localparam logic [2:0]  KIND_FP16 = 3'd1, KIND_BF16 = 3'd2,
                          KIND_E4M3 = 3'd3, KIND_E5M2 = 3'd4, KIND_E2M1 = 3'd5;
  localparam logic [31:0] QNAN = 32'h7FC00000;
  localparam int          AW   = 532;   // accumulator width, signed
  localparam int          LSB  = 266;   // accumulator bit 0 has weight 2^-LSB

  logic [255:0] a_q, b_q;
  logic [511:0] acc;
  logic [1:0]   row;
  logic [2:0]   kind_q;

  function automatic logic [31:0] dot8(input logic [63:0] x, input logic [63:0] w);
    logic signed [31:0] s;
    s = 32'sd0;
    for (int k = 0; k < 8; k++)
      s = s + $signed(x[8*k +: 8]) * $signed(w[8*k +: 8]);
    return s;
  endfunction

  // Element width in bits for each FP kind.
  function automatic int ebits(input logic [2:0] k);
    case (k)
      KIND_FP16, KIND_BF16: return 16;
      KIND_E2M1:            return 4;
      default:              return 8;   // E4M3, E5M2
    endcase
  endfunction

  // Decode one element (right-aligned in x, sign at bit ebits-1):
  // {nan, inf, zero, significand[10:0], exponent of its LSB[9:0]}.
  function automatic logic [23:0] elem_unpack(input logic [15:0] x, input logic [2:0] fk);
    int          e, eb, fb, bias, emax;
    logic [10:0] f;
    logic        nan, inf;
    case (fk)
      KIND_FP16: begin eb = 5; fb = 10; end
      KIND_BF16: begin eb = 8; fb = 7;  end
      KIND_E4M3: begin eb = 4; fb = 3;  end
      KIND_E5M2: begin eb = 5; fb = 2;  end
      default:   begin eb = 2; fb = 1;  end   // E2M1
    endcase
    bias = (1 << (eb - 1)) - 1;
    emax = (1 << eb) - 1;
    e    = int'((x >> fb) & 16'((1 << eb) - 1));
    f    = 11'(x & 16'((1 << fb) - 1));
    nan  = 1'b0;
    inf  = 1'b0;
    if (fk == KIND_E4M3)
      nan = (e == emax) && (f == 11'h7);          // no infinities
    else if (fk != KIND_E2M1) begin             // E2M1 is all finite
      nan = (e == emax) && (f != 11'd0);
      inf = (e == emax) && (f == 11'd0);
    end
    return {nan, inf, e == 0 && f == 11'd0, f | 11'((e != 0) << fb),
            10'(((e == 0) ? 1 : e) - bias - fb)};
  endfunction

  // round_fp32(c + sum_k x[k] * w[k]) over the 4, 8 or 16 elements of a
  // 64-bit row and column.
  function automatic logic [31:0] dotf(input logic [63:0] x, input logic [63:0] w,
                                       input logic [31:0] c, input logic [2:0] fk);
    logic              any_nan, pos_inf, neg_inf, nx, ix, zx, nw, iw, zw, s;
    logic [10:0]       mx, mw;
    logic [21:0]       p;
    logic [23:0]       ux, uw;
    int                lx, lw, ec, msb, ulp, r, expf, eb;
    logic signed [AW-1:0] sum, t;
    logic [AW-1:0]     mag;
    logic [24:0]       mant;
    logic              guard, sticky;

    any_nan = (c[30:23] == 8'hFF) && (c[22:0] != 23'd0);
    pos_inf = (c[30:23] == 8'hFF) && (c[22:0] == 23'd0) && !c[31];
    neg_inf = (c[30:23] == 8'hFF) && (c[22:0] == 23'd0) &&  c[31];

    // C as a fixed-point term (its LSB is at 2^(ec - 150)).
    ec  = (c[30:23] == 8'd0) ? 1 : int'(c[30:23]);
    t   = AW'({c[30:23] != 8'd0, c[22:0]}) << (ec - 150 + LSB);
    sum = (c[30:23] == 8'hFF) ? '0 : (c[31] ? -t : t);

    eb = ebits(fk);
    for (int k = 0; k < 16; k++) begin
      if (k * eb >= 64) break;
      ux = elem_unpack(16'((x >> (k * eb)) & ((64'd1 << eb) - 64'd1)), fk);
      uw = elem_unpack(16'((w >> (k * eb)) & ((64'd1 << eb) - 64'd1)), fk);
      {nx, ix, zx, mx} = ux[23:10];
      {nw, iw, zw, mw} = uw[23:10];
      lx = int'($signed(ux[9:0]));
      lw = int'($signed(uw[9:0]));
      s = x[k*eb + eb - 1] ^ w[k*eb + eb - 1];
      if (nx || nw || (ix && zw) || (iw && zx)) any_nan = 1'b1;
      else if (ix || iw) begin
        if (s) neg_inf = 1'b1;
        else   pos_inf = 1'b1;
      end else begin
        p   = mx * mw;
        t   = AW'(p) << (lx + lw + LSB);
        sum = s ? sum - t : sum + t;
      end
    end

    if (any_nan || (pos_inf && neg_inf)) return QNAN;
    if (pos_inf) return 32'h7F800000;
    if (neg_inf) return 32'hFF800000;
    if (sum == '0) return 32'd0;

    mag = sum[AW-1] ? -sum : sum;
    msb = 0;
    for (int i = 0; i < AW; i++) if (mag[i]) msb = i;
    ulp    = (msb - LSB - 23 > -149) ? msb - LSB - 23 : -149;
    r      = ulp + LSB;                   // always >= 117, so guard bits exist
    mant   = 25'(mag >> r);
    guard  = mag[r-1];
    sticky = |(mag & ((AW'(1) << (r - 1)) - AW'(1)));
    mant   = mant + 25'(guard & (sticky | mant[0]));
    if (mant[24]) begin
      mant = mant >> 1;
      ulp  = ulp + 1;
    end
    expf = mant[23] ? ulp + 150 : 0;
    if (expf >= 255) return {sum[AW-1], 8'hFF, 23'd0};
    return {sum[AW-1], expf[7:0], mant[22:0]};
  endfunction

  always_ff @(posedge clk) begin
    done <= 1'b0;
    if (rst) begin
      busy <= 1'b0;
      row  <= 2'd0;
    end else if (start && !busy) begin
      a_q    <= a;
      b_q    <= b;
      acc    <= {c_hi, c_lo};
      kind_q <= kind;
      row    <= 2'd0;
      busy   <= 1'b1;
    end else if (busy) begin
      for (int c = 0; c < 4; c++) begin
        if (kind_q >= KIND_FP16 && kind_q <= KIND_E2M1)
          acc[32*(4*row + c) +: 32] <= dotf(a_q[64*row +: 64], b_q[64*c +: 64],
                                            acc[32*(4*row + c) +: 32], kind_q);
        else
          acc[32*(4*row + c) +: 32] <= acc[32*(4*row + c) +: 32] + dot8(a_q[64*row +: 64], b_q[64*c +: 64]);
      end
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
