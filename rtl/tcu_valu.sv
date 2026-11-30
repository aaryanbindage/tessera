// Lane-parallel vector ALU. Purely combinational; one result per lane per cycle.
// Each lane has an integer datapath and an IEEE-754 binary32 FPU. Also
// produces the per-lane compare vector and a masked lane reduction.
module tcu_valu #(
  parameter int LANES = 8
) (
  input  logic [5:0]          op,
  input  logic [LANES*32-1:0] a,          // va
  input  logic [LANES*32-1:0] b,          // vb
  input  logic [LANES*32-1:0] c,          // old vd (accumulator for VMAC / VDP4 / VFMA)
  input  logic [31:0]         s,          // scalar operand, broadcast to all lanes
  input  logic [LANES-1:0]    lane_mask,  // active lanes, used by VREDSUM
  output logic [LANES*32-1:0] y,
  output logic [LANES-1:0]    cmp,
  output logic [31:0]         redsum
);
  `include "tcu_defs.svh"

  localparam logic [31:0] FP_ONE      = 32'h3F800000;
  localparam logic [31:0] FP_NEG_ZERO = 32'h80000000;

  // Signed int8 x4 dot product, the INT8 "dp4" primitive.
  function automatic logic [31:0] dot4(input logic [31:0] x, input logic [31:0] w);
    logic signed [31:0] acc;
    acc = 32'sd0;
    for (int k = 0; k < 4; k++)
      acc = acc + $signed(x[8*k +: 8]) * $signed(w[8*k +: 8]);
    return acc;
  endfunction

  for (genvar i = 0; i < LANES; i++) begin : g_lane
    logic [31:0] ai, bi, ci, yi, prod, fb, fc;
    logic [31:0] f_fma, f_min, f_max, f_cif, f_cfi;
    logic        f_lt, f_eq;

    assign ai = a[32*i +: 32];
    assign bi = b[32*i +: 32];
    assign ci = c[32*i +: 32];

    // FADD, FSUB and FMUL run through the fused multiply-add.
    assign fb = (op == OP_VFADD || op == OP_VFSUB) ? FP_ONE : bi;
    assign fc = (op == OP_VFMA)  ? ci :
                (op == OP_VFMUL) ? FP_NEG_ZERO :
                (op == OP_VFSUB) ? (bi ^ 32'h80000000) : bi;

    tcu_fpu u_fpu (
      .a        (ai),
      .b        (fb),
      .c        (fc),
      .fma_y    (f_fma),
      .min_y    (f_min),
      .max_y    (f_max),
      .lt       (f_lt),
      .eq       (f_eq),
      .cvt_if_y (f_cif),
      .cvt_fi_y (f_cfi)
    );

    // One shared 32x32 multiplier per lane serves VMUL, VMULS and VMAC.
    assign prod = ai * ((op == OP_VMULS) ? s : bi);

    always_comb begin
      case (op)
        OP_VADD:   yi = ai + bi;
        OP_VSUB:   yi = ai - bi;
        OP_VMUL:   yi = prod;
        OP_VAND:   yi = ai & bi;
        OP_VOR:    yi = ai | bi;
        OP_VXOR:   yi = ai ^ bi;
        OP_VSHL:   yi = ai << bi[4:0];
        OP_VSHR:   yi = ai >> bi[4:0];
        OP_VSRA:   yi = $signed(ai) >>> bi[4:0];
        OP_VMIN:   yi = ($signed(ai) < $signed(bi)) ? ai : bi;
        OP_VMAX:   yi = ($signed(ai) > $signed(bi)) ? ai : bi;
        OP_VADDS:  yi = ai + s;
        OP_VMULS:  yi = prod;
        OP_VBCAST: yi = s;
        OP_VLANE:  yi = i;
        OP_VMAC:   yi = ci + prod;
        OP_VDP4:   yi = ci + dot4(ai, bi);
        OP_VFADD, OP_VFSUB, OP_VFMUL, OP_VFMA:
                   yi = f_fma;
        OP_VFMIN:  yi = f_min;
        OP_VFMAX:  yi = f_max;
        OP_VCVTIF: yi = f_cif;
        OP_VCVTFI: yi = f_cfi;
        default:   yi = 32'd0;
      endcase
    end

    assign y[32*i +: 32] = yi;
    assign cmp[i] = (op == OP_VCMPEQ)  ? (ai == bi) :
                    (op == OP_VFCMPLT) ? f_lt :
                    (op == OP_VFCMPEQ) ? f_eq :
                    ($signed(ai) < $signed(bi));
  end

  always_comb begin : reduce
    redsum = 32'd0;
    for (int i = 0; i < LANES; i++)
      if (lane_mask[i]) redsum = redsum + a[32*i +: 32];
  end
endmodule
