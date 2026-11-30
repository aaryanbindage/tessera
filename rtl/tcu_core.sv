// Tessera Compute Unit (TCU), RTL reference implementation.
//
// A multithreaded SIMD core: NWAVES waves share one LANES-wide datapath.
// Pipeline is three stages, F (wave select + instruction fetch), E (decode,
// register read, execute, scratch access) and W (writeback). Each wave has at
// most one instruction in flight, so there are no intra-wave hazards and no
// forwarding network: other waves fill the pipeline instead, the same latency
// hiding approach GPUs use. With 3 or more ready waves the CU issues one
// instruction per cycle.
//
// Long-latency ops (global memory, MMA) leave the pipeline and park the wave
// until the unit completes. If the unit is busy, the instruction is replayed.
//
// Constraints: LANES must be 8 (MMA operands are 256 bits); NWAVES must be a
// power of two.
module tcu_core #(
  parameter int          LANES         = 8,
  parameter int          NWAVES        = 4,
  parameter int          IMEM_DEPTH    = 256,
  parameter int          SCRATCH_WORDS = 1024,
  parameter logic [31:0] CU_ID         = 32'd0
) (
  input  logic                          clk,
  input  logic                          rst,
  // host: program load and launch
  input  logic                          imem_we,
  input  logic [$clog2(IMEM_DEPTH)-1:0] imem_waddr,
  input  logic [31:0]                   imem_wdata,
  input  logic                          start,
  input  logic [$clog2(NWAVES):0]       num_waves,
  output logic                          busy,
  output logic                          done,
  // global memory
  output logic                          mem_req_valid,
  input  logic                          mem_req_ready,
  output logic                          mem_req_we,
  output logic                          mem_req_wide,
  output logic [31:0]                   mem_req_addr,
  output logic [LANES*32-1:0]           mem_req_wdata,
  output logic [LANES-1:0]              mem_req_wmask,
  input  logic                          mem_resp_valid,
  input  logic [LANES*32-1:0]           mem_resp_rdata,
  // performance counters
  output logic [31:0]                   perf_cycles,
  output logic [31:0]                   perf_instret
);
  `include "tcu_defs.svh"

  localparam int IW = $clog2(IMEM_DEPTH);
  localparam int WW = (NWAVES > 1) ? $clog2(NWAVES) : 1;
  localparam int VW = LANES * 32;

  // ---------------------------------------------------------------- state
  logic [31:0]       imem  [0:IMEM_DEPTH-1];
  logic [IW-1:0]     pc    [0:NWAVES-1];
  logic [LANES-1:0]  vmask [0:NWAVES-1];
  logic [31:0]       sreg  [0:NWAVES*16-1];
  logic [VW-1:0]     vreg  [0:NWAVES*16-1];
  logic [NWAVES-1:0] active, ready, at_bar;
  logic [WW:0]       nw_q;
  logic              running;

  // ---------------------------------------------------------------- F: wave select
  logic [NWAVES-1:0] cand;
  logic              pick_valid;
  logic [WW-1:0]     pick, rr_last;

  assign cand = active & ready & ~at_bar;

  // Round-robin: the first candidate after the last picked wave wins.
  always_comb begin : wave_select
    logic [WW-1:0] idx;
    pick_valid = 1'b0;
    pick       = '0;
    for (int k = NWAVES; k >= 1; k--) begin
      idx = rr_last + k[WW-1:0];
      if (cand[idx]) begin
        pick_valid = 1'b1;
        pick       = idx;
      end
    end
  end

  logic          f_valid;
  logic [WW-1:0] f_wave;
  logic [IW-1:0] f_pc;
  logic [31:0]   f_ins;

  always_ff @(posedge clk) begin
    if (imem_we) imem[imem_waddr] <= imem_wdata;
    f_ins <= imem[pc[pick]];
  end

  // ---------------------------------------------------------------- E: decode / read / execute
  logic [5:0]  op;
  logic [3:0]  rd, ra, rb;
  logic [31:0] imm18;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] imm14;  // only the low IW bits feed branch targets
  /* verilator lint_on UNUSEDSIGNAL */

  assign op    = f_ins[31:26];
  assign rd    = f_ins[25:22];
  assign ra    = f_ins[21:18];
  assign rb    = f_ins[17:14];
  assign imm18 = {{14{f_ins[17]}}, f_ins[17:0]};
  assign imm14 = {{18{f_ins[13]}}, f_ins[13:0]};

  logic [31:0]      sa, sb, sd;
  logic [VW-1:0]    va, vb, vc, vc_lo, vc_hi;
  logic [LANES-1:0] cur_mask;
  logic [31:0]      ea;

  assign sa       = sreg[{f_wave, ra}];
  assign sb       = sreg[{f_wave, rb}];
  assign sd       = sreg[{f_wave, rd}];
  assign va       = vreg[{f_wave, ra}];
  assign vb       = vreg[{f_wave, rb}];
  assign vc       = vreg[{f_wave, rd}];
  assign vc_lo    = vreg[{f_wave, rd[3:1], 1'b0}];
  assign vc_hi    = vreg[{f_wave, rd[3:1], 1'b1}];
  assign cur_mask = vmask[f_wave];
  assign ea       = sa + imm18;

  logic [VW-1:0]    valu_y;
  logic [LANES-1:0] valu_cmp;
  logic [31:0]      valu_redsum;

  tcu_valu #(.LANES(LANES)) u_valu (
    .op        (op),
    .a         (va),
    .b         (vb),
    .c         (vc),
    .s         ((op == OP_VBCAST) ? sa : sb),
    .lane_mask (cur_mask),
    .y         (valu_y),
    .cmp       (valu_cmp),
    .redsum    (valu_redsum)
  );

  logic             lsu_can_accept, lsu_idle, mxu_busy;
  logic             s_we, v_we, scr_req, scr_we, scr_load;
  logic             lsu_go, lsu_we_c, lsu_wide_c, mxu_go, replay, is_halt, is_bar;
  logic             mask_we;
  logic [LANES-1:0] mask_new;
  logic [31:0]      s_res;
  logic [IW-1:0]    next_pc;

  always_comb begin : execute
    s_res      = 32'd0;
    s_we       = 1'b0;
    v_we       = 1'b0;
    scr_req    = 1'b0;
    scr_we     = 1'b0;
    scr_load   = 1'b0;
    lsu_go     = 1'b0;
    lsu_we_c   = 1'b0;
    lsu_wide_c = 1'b0;
    mxu_go     = 1'b0;
    replay     = 1'b0;
    is_halt    = 1'b0;
    is_bar     = 1'b0;
    mask_we    = 1'b0;
    mask_new   = cur_mask;
    next_pc    = f_pc + 1'b1;

    case (op)
      OP_SADD:  begin s_res = sa + sb;           s_we = 1'b1; end
      OP_SSUB:  begin s_res = sa - sb;           s_we = 1'b1; end
      OP_SMUL:  begin s_res = sa * sb;           s_we = 1'b1; end
      OP_SAND:  begin s_res = sa & sb;           s_we = 1'b1; end
      OP_SOR:   begin s_res = sa | sb;           s_we = 1'b1; end
      OP_SXOR:  begin s_res = sa ^ sb;           s_we = 1'b1; end
      OP_SSHL:  begin s_res = sa << sb[4:0];     s_we = 1'b1; end
      OP_SSHR:  begin s_res = sa >> sb[4:0];     s_we = 1'b1; end
      OP_SADDI: begin s_res = sa + imm18;        s_we = 1'b1; end
      OP_SLUI:  begin s_res = {f_ins[17:0], 14'd0}; s_we = 1'b1; end
      OP_SGET: begin
        s_we = 1'b1;
        case (f_ins[2:0])
          SGET_WAVE_ID: s_res = 32'(f_wave);
          SGET_NWAVES:  s_res = 32'(nw_q);
          SGET_LANES:   s_res = LANES;
          SGET_CU_ID:   s_res = CU_ID;
          SGET_CYCLES:  s_res = perf_cycles;
          default:      s_res = 32'd0;
        endcase
      end
      OP_VREDSUM: begin s_res = valu_redsum; s_we = 1'b1; end

      OP_BEQ: if (sa == sb)                   next_pc = f_pc + imm14[IW-1:0];
      OP_BNE: if (sa != sb)                   next_pc = f_pc + imm14[IW-1:0];
      OP_BLT: if ($signed(sa) < $signed(sb))  next_pc = f_pc + imm14[IW-1:0];
      OP_JMP:                                 next_pc = f_pc + imm18[IW-1:0];

      OP_VADD, OP_VSUB, OP_VMUL, OP_VAND, OP_VOR, OP_VXOR, OP_VSHL, OP_VSHR,
      OP_VSRA, OP_VMIN, OP_VMAX, OP_VADDS, OP_VMULS, OP_VBCAST, OP_VLANE,
      OP_VMAC, OP_VDP4:
        v_we = 1'b1;

      OP_VCMPLT, OP_VCMPEQ: begin mask_we = 1'b1; mask_new = valu_cmp;  end
      OP_MASKALL:           begin mask_we = 1'b1; mask_new = '1;        end
      OP_MASKNOT:           begin mask_we = 1'b1; mask_new = ~cur_mask; end

      OP_VLDS: begin scr_req = 1'b1; scr_load = 1'b1; v_we = 1'b1; end
      OP_VSTS: begin scr_req = 1'b1; scr_we = 1'b1; end

      OP_SLD, OP_SST, OP_VLDG, OP_VSTG: begin
        lsu_we_c   = (op == OP_SST)  || (op == OP_VSTG);
        lsu_wide_c = (op == OP_VLDG) || (op == OP_VSTG);
        if (!lsu_can_accept) replay = 1'b1;
        else                 lsu_go = 1'b1;
      end

      OP_MMA: if (mxu_busy) replay = 1'b1; else mxu_go = 1'b1;

      OP_HALT: is_halt = 1'b1;
      OP_BAR:  is_bar  = 1'b1;
      default: ;  // OP_NOP and unassigned opcodes
    endcase
  end

  // ---------------------------------------------------------------- execution units
  logic [VW-1:0] scr_rdata;

  tcu_scratch #(.LANES(LANES), .WORDS(SCRATCH_WORDS)) u_scratch (
    .clk   (clk),
    .req   (f_valid && scr_req),
    .we    (scr_we),
    .addr  (ea),
    .wdata (vc),
    .wmask (cur_mask),
    .rdata (scr_rdata)
  );

  // Each LSU transaction carries a tag naming the wave and register to write back.
  localparam int TAGW = WW + 4 + 2 + LANES;

  logic             lsu_done;
  logic [VW-1:0]    lsu_rdata;
  logic [TAGW-1:0]  lsu_tag;
  logic [WW-1:0]    lsu_wave;
  logic [3:0]       lsu_rd;
  logic             lsu_isload, lsu_isvec;
  logic [LANES-1:0] lsu_lmask;

  assign {lsu_wave, lsu_rd, lsu_isload, lsu_isvec, lsu_lmask} = lsu_tag;

  tcu_lsu #(.LANES(LANES), .DEPTH(NWAVES), .TAGW(TAGW)) u_lsu (
    .clk            (clk),
    .rst            (rst),
    .start          (f_valid && lsu_go),
    .we             (lsu_we_c),
    .wide           (lsu_wide_c),
    .addr           (ea),
    .wdata          (lsu_wide_c ? vc : {{(VW-32){1'b0}}, sd}),
    .wmask          (cur_mask),
    .tag            ({f_wave, rd, !lsu_we_c, lsu_wide_c, cur_mask}),
    .can_accept     (lsu_can_accept),
    .idle           (lsu_idle),
    .done           (lsu_done),
    .done_tag       (lsu_tag),
    .rdata          (lsu_rdata),
    .mem_req_valid  (mem_req_valid),
    .mem_req_ready  (mem_req_ready),
    .mem_req_we     (mem_req_we),
    .mem_req_wide   (mem_req_wide),
    .mem_req_addr   (mem_req_addr),
    .mem_req_wdata  (mem_req_wdata),
    .mem_req_wmask  (mem_req_wmask),
    .mem_resp_valid (mem_resp_valid),
    .mem_resp_rdata (mem_resp_rdata)
  );

  logic          mxu_done;
  logic [VW-1:0] mxu_d_lo, mxu_d_hi;

  tcu_mxu u_mxu (
    .clk   (clk),
    .rst   (rst),
    .start (f_valid && mxu_go),
    .a     (va),
    .b     (vb),
    .c_lo  (vc_lo),
    .c_hi  (vc_hi),
    .busy  (mxu_busy),
    .done  (mxu_done),
    .d_lo  (mxu_d_lo),
    .d_hi  (mxu_d_hi)
  );

  // MMA bookkeeping: which wave and register pair receive the result.
  logic [WW-1:0] mxu_wave;
  logic [3:0]    mxu_rd;

  // ---------------------------------------------------------------- W: writeback
  logic             w_valid, w_s_we, w_v_we, w_scr_load, w_set_ready;
  logic [WW-1:0]    w_wave;
  logic [3:0]       w_rd;
  logic [31:0]      w_sres;
  logic [VW-1:0]    w_vres;
  logic [LANES-1:0] w_lmask;

  function automatic logic [VW-1:0] lane_merge(input logic [VW-1:0] old_v,
                                               input logic [VW-1:0] new_v,
                                               input logic [LANES-1:0] m);
    for (int i = 0; i < LANES; i++)
      if (m[i]) old_v[32*i +: 32] = new_v[32*i +: 32];
    return old_v;
  endfunction

  // ---------------------------------------------------------------- control
  logic bar_release, all_idle;

  assign bar_release = (|at_bar) && (&(at_bar | ~active));
  assign all_idle    = !(|active) && !f_valid && !w_valid && lsu_idle && !mxu_busy;
  assign busy        = running;

  always_ff @(posedge clk) begin
    if (rst) begin
      running      <= 1'b0;
      done         <= 1'b0;
      active       <= '0;
      ready        <= '0;
      at_bar       <= '0;
      f_valid      <= 1'b0;
      w_valid      <= 1'b0;
      rr_last      <= '0;
      nw_q         <= '0;
      perf_cycles  <= 32'd0;
      perf_instret <= 32'd0;
      for (int i = 0; i < NWAVES*16; i++) sreg[i] <= 32'd0;
    end else if (start && !running) begin
      running      <= 1'b1;
      done         <= 1'b0;
      nw_q         <= num_waves;
      at_bar       <= '0;
      rr_last      <= '0;
      perf_cycles  <= 32'd0;
      perf_instret <= 32'd0;
      for (int w = 0; w < NWAVES; w++) begin
        pc[w]     <= '0;
        vmask[w]  <= '1;
        active[w] <= (w < num_waves);
        ready[w]  <= (w < num_waves);
      end
    end else if (running) begin
      perf_cycles <= perf_cycles + 32'd1;

      // F
      f_valid <= pick_valid;
      if (pick_valid) begin
        f_wave       <= pick;
        f_pc         <= pc[pick];
        ready[pick]  <= 1'b0;
        rr_last      <= pick;
      end

      // E
      w_valid <= f_valid;
      if (f_valid) begin
        if (!replay)            perf_instret     <= perf_instret + 32'd1;
        if (!replay && !is_halt) pc[f_wave]      <= next_pc;
        if (is_halt)            active[f_wave]   <= 1'b0;
        if (is_bar)             at_bar[f_wave]   <= 1'b1;
        if (mask_we)            vmask[f_wave]    <= mask_new;

        w_wave      <= f_wave;
        w_rd        <= rd;
        w_s_we      <= s_we;
        w_v_we      <= v_we;
        w_scr_load  <= scr_load;
        w_sres      <= s_res;
        w_vres      <= valu_y;
        w_lmask     <= cur_mask;
        w_set_ready <= !(lsu_go || mxu_go || is_halt);

        if (mxu_go) begin
          mxu_wave <= f_wave;
          mxu_rd   <= {rd[3:1], 1'b0};
        end
      end

      // W
      if (w_valid) begin
        if (w_s_we && w_rd != 4'd0)
          sreg[{w_wave, w_rd}] <= w_sres;
        if (w_v_we)
          vreg[{w_wave, w_rd}] <= lane_merge(vreg[{w_wave, w_rd}],
                                             w_scr_load ? scr_rdata : w_vres, w_lmask);
        if (w_set_ready)
          ready[w_wave] <= 1'b1;
      end

      // long-op completion
      if (lsu_done) begin
        if (lsu_isload) begin
          if (lsu_isvec)
            vreg[{lsu_wave, lsu_rd}] <= lane_merge(vreg[{lsu_wave, lsu_rd}], lsu_rdata, lsu_lmask);
          else if (lsu_rd != 4'd0)
            sreg[{lsu_wave, lsu_rd}] <= lsu_rdata[31:0];
        end
        ready[lsu_wave] <= 1'b1;
      end
      if (mxu_done) begin
        vreg[{mxu_wave, mxu_rd}]        <= mxu_d_lo;
        vreg[{mxu_wave, mxu_rd | 4'd1}] <= mxu_d_hi;
        ready[mxu_wave]                 <= 1'b1;
      end

      if (bar_release) at_bar <= '0;

      if (all_idle) begin
        running <= 1'b0;
        done    <= 1'b1;
      end
    end
  end
endmodule
