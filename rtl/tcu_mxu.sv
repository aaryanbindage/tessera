// Matrix unit for one 8-lane group.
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
// Schedule. int8: one output row per cycle, 4 cycles. FP: per output row,
// the four columns accumulate in parallel, one term per cycle (C, then each
// product), in carry-save form, so a step is a placement shift and one 3:2
// compressor with no carry chain. A finalize pipeline shared by the columns
// then resolves (A: add, sign, magnitude) and rounds (B: leading-zero count,
// shift, round), one column per cycle. Cycles per row: K + 1 + 5 for K
// elements per row (4, 8 or 16), so an MMA takes 40 (FP16/BF16), 56 (FP8) or
// 88 (FP4) cycles.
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

  // Leading zeros of x (1024 bits, by halving); 1023 for x == 0.
  function automatic logic [9:0] lzc1024(input logic [1023:0] x);
    logic [1023:0] v;
    logic [9:0]    n;
    v = x;
    n = '0;
    for (int j = 9; j >= 0; j--) begin
      if ((v & ~({1024{1'b1}} >> (1 << j))) == '0) begin
        n[j] = 1'b1;
        v    = v << (1 << j);
      end
    end
    return n;
  endfunction

  // x + y + cin as a Kogge-Stone parallel-prefix adder: log2(AW) levels.
  // Written out so synthesis cannot fall back to a 532-bit ripple chain.
  function automatic logic [AW-1:0] add_ks(input logic [AW-1:0] x, input logic [AW-1:0] y,
                                           input logic cin);
    logic [AW-1:0] g, p, cy;
    g = x & y;
    p = x ^ y;
    // level d: bit i combines with bit i-d; bits below d keep their value
    for (int d = 1; d < AW; d = d * 2) begin
      g = g | (p & (g << d));
      p = p & ((p << d) | ~({AW{1'b1}} << d));
    end
    // g[i] / p[i] now span bits i..0: the carry into bit i+1
    cy = {g[AW-2:0] | (p[AW-2:0] & {(AW-1){cin}}), cin};
    return x ^ y ^ cy;
  endfunction

  // ---------------------------------------------------------------- control
  typedef enum logic [1:0] {S_IDLE, S_INT, S_ACC, S_FIN} state_t;
  state_t     state;
  logic [4:0] k;       // S_ACC: 0 = C term, 1..K = element k-1
  logic [2:0] fi;      // S_FIN: column entering stage A (0-3); 4 drains stage B
  logic [4:0] kmax;

  always_comb
    case (kind_q)
      KIND_FP16, KIND_BF16: kmax = 5'd4;
      KIND_E2M1:            kmax = 5'd16;
      default:              kmax = 5'd8;
    endcase

  // ---------------------------------------------------------------- accumulate
  logic [AW-1:0] cs_s [0:3], cs_c [0:3];   // carry-save accumulators: value = s + c
  logic [3:0]    f_nan, f_pinf, f_ninf;
  logic [AW-1:0] t_val [0:3];
  logic [3:0]    t_neg, t_nan, t_pinf, t_ninf;

  // The term each column adds this cycle: C (k = 0) or one product.
  always_comb begin : terms
    for (int col = 0; col < 4; col++) begin
      logic [31:0] cw;
      logic [63:0] xr, wc;
      logic [23:0] ux, uw, v;
      logic        nx, ix, zx, nw, iw, zw, sg;
      logic [10:0] mx, mw;
      int          eb, sh, ec, e0;
      cw  = acc[32*(4*row + col) +: 32];
      xr  = a_q[64*row +: 64];
      wc  = b_q[64*col +: 64];
      eb  = ebits(kind_q);
      e0  = (int'(k) - 1) * eb;
      v   = '0;
      sh  = 0;
      sg  = 1'b0;
      ux  = '0;
      uw  = '0;
      ec  = 0;
      {nx, ix, zx, mx, nw, iw, zw, mw} = '0;
      t_nan[col]  = 1'b0;
      t_pinf[col] = 1'b0;
      t_ninf[col] = 1'b0;
      if (k == 5'd0) begin
        // C as a fixed-point term (its LSB is at 2^(ec - 150))
        ec = (cw[30:23] == 8'd0) ? 1 : int'(cw[30:23]);
        if (cw[30:23] == 8'hFF) begin
          t_nan[col]  = cw[22:0] != 23'd0;
          t_pinf[col] = cw[22:0] == 23'd0 && !cw[31];
          t_ninf[col] = cw[22:0] == 23'd0 &&  cw[31];
        end else begin
          v  = {cw[30:23] != 8'd0, cw[22:0]};
          sh = ec - 150 + LSB;
          sg = cw[31];
        end
      end else begin
        ux = elem_unpack(16'((xr >> e0) & ((64'd1 << eb) - 64'd1)), kind_q);
        uw = elem_unpack(16'((wc >> e0) & ((64'd1 << eb) - 64'd1)), kind_q);
        {nx, ix, zx, mx} = ux[23:10];
        {nw, iw, zw, mw} = uw[23:10];
        sg = xr[e0 + eb - 1] ^ wc[e0 + eb - 1];
        if (nx || nw || (ix && zw) || (iw && zx)) t_nan[col] = 1'b1;
        else if (ix || iw) begin
          t_pinf[col] = !sg;
          t_ninf[col] =  sg;
        end else begin
          v  = 24'(mx * mw);
          sh = int'($signed(ux[9:0])) + int'($signed(uw[9:0])) + LSB;
        end
      end
      t_val[col] = AW'(v) << sh;
      t_neg[col] = sg;                     // (a negated zero term is still zero)
    end
  end

  // ---------------------------------------------------------------- finalize
  // Stage A registers one column's resolved sign and magnitude; stage B
  // rounds it to binary32.
  logic [1:0]    fa_col;
  logic          fa_v, fa_neg, fa_zero, fa_nan, fa_pinf, fa_ninf;
  logic [AW-1:0] fa_mag;
  logic [31:0]   fb_y;

  always_comb begin : round
    int          msb, ulp, r, expf;
    logic [24:0] mant;
    logic        guard, sticky;
    msb    = AW - 1 - int'(lzc1024({fa_mag, (1024 - AW)'(0)}));
    ulp    = (msb - LSB - 23 > -149) ? msb - LSB - 23 : -149;
    r      = ulp + LSB;                   // always >= 117, so guard bits exist
    mant   = 25'(fa_mag >> r);
    guard  = fa_mag[r-1];
    sticky = |(fa_mag << (AW + 1 - r));   // bits below the guard bit
    mant   = mant + 25'(guard & (sticky | mant[0]));
    if (mant[24]) begin
      mant = mant >> 1;
      ulp  = ulp + 1;
    end
    expf = mant[23] ? ulp + 150 : 0;
    if (fa_nan || (fa_pinf && fa_ninf)) fb_y = QNAN;
    else if (fa_pinf)                   fb_y = 32'h7F800000;
    else if (fa_ninf)                   fb_y = 32'hFF800000;
    else if (fa_zero)                   fb_y = 32'd0;
    else if (expf >= 255)               fb_y = {fa_neg, 8'hFF, 23'd0};
    else                                fb_y = {fa_neg, expf[7:0], mant[22:0]};
  end

  // ---------------------------------------------------------------- sequencer
  always_ff @(posedge clk) begin
    done <= 1'b0;
    fa_v <= 1'b0;
    if (rst) begin
      state <= S_IDLE;
      busy  <= 1'b0;
    end else begin
      case (state)
        S_IDLE:
          if (start) begin
            a_q    <= a;
            b_q    <= b;
            acc    <= {c_hi, c_lo};
            kind_q <= kind;
            row    <= 2'd0;
            k      <= 5'd0;
            busy   <= 1'b1;
            if (kind >= KIND_FP16 && kind <= KIND_E2M1) state <= S_ACC;
            else                                         state <= S_INT;
          end

        S_INT: begin
          for (int c = 0; c < 4; c++)
            acc[32*(4*row + c) +: 32] <= acc[32*(4*row + c) +: 32] + dot8(a_q[64*row +: 64], b_q[64*c +: 64]);
          row <= row + 2'd1;
          if (row == 2'd3) begin
            busy  <= 1'b0;
            done  <= 1'b1;
            state <= S_IDLE;
          end
        end

        S_ACC: begin
          for (int c = 0; c < 4; c++) begin
            logic [AW-1:0] s0, c0, t;
            s0 = (k == 5'd0) ? '0 : cs_s[c];
            c0 = (k == 5'd0) ? '0 : cs_c[c];
            t  = t_neg[c] ? ~t_val[c] : t_val[c];    // -x = ~x + 1; the 1 enters as a carry
            cs_s[c]   <= s0 ^ c0 ^ t;
            cs_c[c]   <= (((s0 & c0) | (s0 & t) | (c0 & t)) << 1) | AW'(t_neg[c]);
            f_nan[c]  <= (k != 5'd0 && f_nan[c])  || t_nan[c];
            f_pinf[c] <= (k != 5'd0 && f_pinf[c]) || t_pinf[c];
            f_ninf[c] <= (k != 5'd0 && f_ninf[c]) || t_ninf[c];
          end
          if (k == kmax) begin
            fi    <= 3'd0;
            state <= S_FIN;
          end
          k <= k + 5'd1;
        end

        S_FIN: begin
          if (fi < 3'd4) begin : stage_a
            logic [AW-1:0] sum, neg, ns, nc;
            // -(s + c) = ~s + ~c + 2: fold the 2 in with a 3:2 compressor
            ns      = ~cs_s[fi[1:0]] ^ ~cs_c[fi[1:0]] ^ AW'(2);
            nc      = ((~cs_s[fi[1:0]] & ~cs_c[fi[1:0]]) |
                       ((~cs_s[fi[1:0]] | ~cs_c[fi[1:0]]) & AW'(2))) << 1;
            sum     = add_ks(cs_s[fi[1:0]], cs_c[fi[1:0]], 1'b0);
            neg     = add_ks(ns, nc, 1'b0);
            fa_v    <= 1'b1;
            fa_col  <= fi[1:0];
            fa_neg  <= sum[AW-1];
            fa_mag  <= sum[AW-1] ? neg : sum;
            fa_zero <= sum == '0;
            fa_nan  <= f_nan[fi[1:0]];
            fa_pinf <= f_pinf[fi[1:0]];
            fa_ninf <= f_ninf[fi[1:0]];
          end
          if (fa_v) acc[32*(4*int'(row) + int'(fa_col)) +: 32] <= fb_y;   // stage B
          fi <= fi + 3'd1;
          if (fi == 3'd4) begin
            row <= row + 2'd1;
            k   <= 5'd0;
            if (row == 2'd3) begin
              busy  <= 1'b0;
              done  <= 1'b1;
              state <= S_IDLE;
            end else begin
              state <= S_ACC;
            end
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end

  assign d_lo = acc[255:0];
  assign d_hi = acc[511:256];
endmodule
