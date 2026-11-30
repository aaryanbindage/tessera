// TVX opcodes (Tessera Vector ISA). Included inside module bodies, so no include guard.
// Encoding: [31:26] op | [25:22] rd | [21:18] ra | [17:14] rb | [17:0] imm18 or [13:0] imm14
// See docs/isa.md for semantics.

localparam logic [5:0]
  // scalar
  OP_NOP     = 6'h00,
  OP_HALT    = 6'h01,
  OP_SADD    = 6'h02,
  OP_SSUB    = 6'h03,
  OP_SMUL    = 6'h04,
  OP_SAND    = 6'h05,
  OP_SOR     = 6'h06,
  OP_SXOR    = 6'h07,
  OP_SSHL    = 6'h08,
  OP_SSHR    = 6'h09,
  OP_SADDI   = 6'h0A,
  OP_SLUI    = 6'h0B,
  OP_BEQ     = 6'h0C,
  OP_BNE     = 6'h0D,
  OP_BLT     = 6'h0E,
  OP_JMP     = 6'h0F,
  OP_SGET    = 6'h10,
  OP_SLD     = 6'h11,
  OP_SST     = 6'h12,
  // vector ALU
  OP_VADD    = 6'h20,
  OP_VSUB    = 6'h21,
  OP_VMUL    = 6'h22,
  OP_VAND    = 6'h23,
  OP_VOR     = 6'h24,
  OP_VXOR    = 6'h25,
  OP_VSHL    = 6'h26,
  OP_VSHR    = 6'h27,
  OP_VMIN    = 6'h28,
  OP_VMAX    = 6'h29,
  OP_VADDS   = 6'h2A,
  OP_VMULS   = 6'h2B,
  OP_VBCAST  = 6'h2C,
  OP_VLANE   = 6'h2D,
  OP_VMAC    = 6'h2E,
  OP_VDP4    = 6'h2F,
  OP_VREDSUM = 6'h30,
  OP_VCMPLT  = 6'h31,
  OP_VCMPEQ  = 6'h32,
  OP_MASKALL = 6'h33,
  OP_MASKNOT = 6'h34,
  OP_VSRA    = 6'h35,
  // memory, matrix, sync
  OP_VLDS    = 6'h38,
  OP_VSTS    = 6'h39,
  OP_VLDG    = 6'h3A,
  OP_VSTG    = 6'h3B,
  OP_MMA     = 6'h3D,
  OP_BAR     = 6'h3E;

// SGET selectors
localparam logic [2:0]
  SGET_WAVE_ID  = 3'd0,
  SGET_NWAVES   = 3'd1,
  SGET_LANES    = 3'd2,
  SGET_CU_ID    = 3'd3,
  SGET_CYCLES   = 3'd4;
