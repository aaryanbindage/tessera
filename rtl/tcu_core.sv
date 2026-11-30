// Tessera Compute Unit quadrant.
//
// A multithreaded SIMD core: NWAVES waves share one LANES-wide datapath.
// Pipeline is three stages, F (wave select + instruction fetch), E (decode,
// register read, execute) and W (writeback). Each wave has at most one
// instruction in the F/E/W pipeline, so pipeline results never need
// forwarding: other waves fill the pipeline instead, the same latency hiding
// approach GPUs use. With 3 or more ready waves the quadrant issues one
// instruction per cycle.
//
// Long-latency ops (global memory, MMA, FP add/mul/FMA) leave the pipeline and
// complete later, so one wave can have many in flight. A per-wave scoreboard
// marks their destination registers pending; an instruction that names a
// pending register is replayed (RAW and WAW). Operands are read at issue, so
// there are no WAR hazards. A barrier waits until the wave has nothing in
// flight. If a unit or the shared scratch is busy, the instruction is replayed.
//
// A compute unit (tcu_cu) holds NQUAD quadrants that share the tile scratch,
// the memory port and barriers. Wave g of a launch runs on quadrant
// g mod NQUAD, in slot g / NQUAD.
//
// Constraint: LANES must be a multiple of 8 (MMA works on 8-lane groups).
module tcu_core #(
  parameter int          LANES      = 8,
  parameter int          NWAVES     = 4,
  parameter int          NQUAD      = 1,
  parameter int          QUAD_ID    = 0,
  parameter int          IMEM_DEPTH = 256,
  parameter logic [31:0] CU_ID      = 32'd0,
  localparam int         NWW        = $clog2(NWAVES * NQUAD + 1)
) (
  input  logic                          clk,
  input  logic                          rst,
  // host: program load and launch
  input  logic                          imem_we,
  input  logic [$clog2(IMEM_DEPTH)-1:0] imem_waddr,
  input  logic [31:0]                   imem_wdata,
  input  logic                          start,
  input  logic [NWW-1:0]                num_waves,   // waves in the whole CU launch
  output logic                          busy,
  output logic                          done,
  // compute-unit barrier
  output logic                          bar_all,     // every active wave is at a barrier
  output logic                          bar_any,     // some wave is at a barrier
  input  logic                          bar_release,
  // shared tile scratch (granted in the same cycle; read data the next cycle)
  output logic                          scr_req,
  output logic                          scr_we,
  output logic [31:0]                   scr_addr,
  output logic [LANES*32-1:0]           scr_wdata,
  output logic [LANES-1:0]              scr_wmask,
  input  logic                          scr_gnt,
  input  logic [LANES*32-1:0]           scr_rdata,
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

  localparam int IW     = $clog2(IMEM_DEPTH);
  localparam int WW     = (NWAVES > 1) ? $clog2(NWAVES) : 1;
  localparam int VW     = LANES * 32;
  localparam int GROUPS = LANES / 8;

  // ---------------------------------------------------------------- state
  logic [31:0]       imem  [0:IMEM_DEPTH-1];
  logic [IW-1:0]     pc    [0:NWAVES-1];
  logic [LANES-1:0]  vmask [0:NWAVES-1];
  logic [31:0]       sreg  [0:NWAVES*16-1];
  logic [VW-1:0]     vreg  [0:NWAVES*16-1];
  logic [NWAVES-1:0] active, ready, at_bar;
  logic [15:0]       spend [0:NWAVES-1];   // scoreboard: scalar registers pending
  logic [15:0]       vpend [0:NWAVES-1];   // scoreboard: vector registers pending
  logic [7:0]        outst [0:NWAVES-1];   // long ops in flight, including stores
  logic [NWW-1:0]    nw_q;
  logic              running;

  // ---------------------------------------------------------------- F: wave select
  logic [NWAVES-1:0] cand;
  logic              pick_valid;
  logic [WW-1:0]     pick, rr_last;

  assign cand = active & ready & ~at_bar;

  // Round-robin: the first candidate after the last picked wave wins.
  always_comb begin : wave_select
    /* verilator lint_off UNUSEDSIGNAL */
    int idx;
    /* verilator lint_on UNUSEDSIGNAL */
    pick_valid = 1'b0;
    pick       = '0;
    for (int k = NWAVES; k >= 1; k--) begin
      idx = (int'(rr_last) + k) % NWAVES;
      if (cand[idx]) begin
        pick_valid = 1'b1;
        pick       = WW'(idx);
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

  logic [15:0] sp_cur, vp_cur;
  logic        hazard;

  assign sp_cur = spend[f_wave];
  assign vp_cur = vpend[f_wave];
  assign hazard = sp_cur[ra] || sp_cur[rb] || sp_cur[rd] ||
                  vp_cur[ra] || vp_cur[rb] || vp_cur[rd] ||
                  (op == OP_MMA && vp_cur[{rd[3:1], 1'b1}]);

  logic             lsu_can_accept, lsu_idle, mxu_busy;
  logic             s_we, v_we, scr_op, scr_we_c, scr_load;
  logic             lsu_go, lsu_we_c, lsu_wide_c, mxu_go, fma_go, replay, is_halt, is_bar;
  logic             mask_we;
  logic [LANES-1:0] mask_new;
  logic [31:0]      s_res;
  logic [IW-1:0]    next_pc;

  always_comb begin : execute
    s_res      = 32'd0;
    s_we       = 1'b0;
    v_we       = 1'b0;
    scr_op     = 1'b0;
    scr_we_c   = 1'b0;
    scr_load   = 1'b0;
    lsu_go     = 1'b0;
    lsu_we_c   = 1'b0;
    lsu_wide_c = 1'b0;
    mxu_go     = 1'b0;
    fma_go     = 1'b0;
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
          SGET_WAVE_ID: s_res = 32'(int'(f_wave) * NQUAD + QUAD_ID);
          SGET_NWAVES:  s_res = 32'(nw_q);
          SGET_LANES:   s_res = LANES;
          SGET_CU_ID:   s_res = CU_ID;
          SGET_CYCLES:  s_res = perf_cycles;
          SGET_QUAD_ID: s_res = QUAD_ID;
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
      OP_VMAC, OP_VDP4, OP_VFMIN, OP_VFMAX, OP_VCVTIF, OP_VCVTFI:
        v_we = 1'b1;

      OP_VFADD, OP_VFSUB, OP_VFMUL, OP_VFMA:
        fma_go = 1'b1;  // fully pipelined: never busy

      OP_VCMPLT, OP_VCMPEQ, OP_VFCMPLT, OP_VFCMPEQ:
                       begin mask_we = 1'b1; mask_new = valu_cmp;  end
      OP_MASKALL:      begin mask_we = 1'b1; mask_new = '1;        end
      OP_MASKNOT:      begin mask_we = 1'b1; mask_new = ~cur_mask; end

      OP_VLDS: begin scr_op = 1'b1; scr_load = 1'b1; v_we = 1'b1; end
      OP_VSTS: begin scr_op = 1'b1; scr_we_c = 1'b1; end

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

    // Scoreboard: wait for in-flight results this instruction names (any
    // register field, conservatively), and for all of them at a barrier.
    if (hazard || (op == OP_BAR && outst[f_wave] != 8'd0)) begin
      {s_we, v_we, scr_op, scr_we_c, scr_load, lsu_go, mxu_go, fma_go} = '0;
      {is_halt, is_bar, mask_we} = '0;
      replay = 1'b1;
    end

    // Another quadrant won the shared scratch this cycle: try again.
    if (scr_op && !scr_gnt) replay = 1'b1;
  end


  // ---------------------------------------------------------------- shared scratch port
  assign scr_req   = f_valid && scr_op;
  assign scr_we    = scr_we_c;
  assign scr_addr  = ea;
  assign scr_wdata = vc;
  assign scr_wmask = cur_mask;

  // ---------------------------------------------------------------- execution units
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

  // One matrix unit per 8-lane group; all groups run in lockstep.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [GROUPS-1:0] mxu_busy_g, mxu_done_g;  // groups run in lockstep; group 0 speaks for all
  /* verilator lint_on UNUSEDSIGNAL */
  logic [VW-1:0]     mxu_d_lo, mxu_d_hi;
  logic              mxu_done;

  for (genvar g = 0; g < GROUPS; g++) begin : g_mxu
    tcu_mxu u_mxu (
      .clk   (clk),
      .rst   (rst),
      .start (f_valid && mxu_go),
      .kind  (f_ins[1:0]),
      .a     (va[256*g +: 256]),
      .b     (vb[256*g +: 256]),
      .c_lo  (vc_lo[256*g +: 256]),
      .c_hi  (vc_hi[256*g +: 256]),
      .busy  (mxu_busy_g[g]),
      .done  (mxu_done_g[g]),
      .d_lo  (mxu_d_lo[256*g +: 256]),
      .d_hi  (mxu_d_hi[256*g +: 256])
    );
  end

  assign mxu_busy = mxu_busy_g[0];
  assign mxu_done = mxu_done_g[0];

  // FP add/sub/mul/FMA pipeline. Its tag names the destination.
  localparam int FTAGW = WW + 4 + LANES;

  logic             fma_busy, fma_done;
  logic [VW-1:0]    fma_y;
  logic [FTAGW-1:0] fma_tag;
  logic [WW-1:0]    fma_wave;
  logic [3:0]       fma_rd;
  logic [LANES-1:0] fma_lmask;

  assign {fma_wave, fma_rd, fma_lmask} = fma_tag;

  tcu_fmau #(.LANES(LANES), .TAGW(FTAGW)) u_fmau (
    .clk      (clk),
    .rst      (rst),
    .start    (f_valid && fma_go),
    .op       (op),
    .a        (va),
    .b        (vb),
    .c        (vc),
    .tag      ({f_wave, rd, cur_mask}),
    .busy     (fma_busy),
    .done     (fma_done),
    .done_tag (fma_tag),
    .y        (fma_y)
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
  logic all_idle;

  assign bar_all  = &(at_bar | ~active);
  assign bar_any  = |at_bar;
  assign all_idle = !(|active) && !f_valid && !w_valid && lsu_idle && !mxu_busy && !fma_busy;
  assign busy     = running;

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
        spend[w]  <= '0;
        vpend[w]  <= '0;
        outst[w]  <= '0;
        pc[w]     <= '0;
        vmask[w]  <= '1;
        active[w] <= (w * NQUAD + QUAD_ID < int'(num_waves));
        ready[w]  <= (w * NQUAD + QUAD_ID < int'(num_waves));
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
        if (!replay)             perf_instret   <= perf_instret + 32'd1;
        if (!replay && !is_halt) pc[f_wave]     <= next_pc;
        if (is_halt)             active[f_wave] <= 1'b0;
        if (is_bar)              at_bar[f_wave] <= 1'b1;
        if (mask_we)             vmask[f_wave]  <= mask_new;

        w_wave      <= f_wave;
        w_rd        <= rd;
        w_s_we      <= s_we && !replay;
        w_v_we      <= v_we && !replay;
        w_scr_load  <= scr_load;
        w_sres      <= s_res;
        w_vres      <= valu_y;
        w_lmask     <= cur_mask;
        w_set_ready <= !is_halt;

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
      end
      if (fma_done) begin
        vreg[{fma_wave, fma_rd}] <= lane_merge(vreg[{fma_wave, fma_rd}], fma_y, fma_lmask);
      end
      if (mxu_done) begin
        vreg[{mxu_wave, mxu_rd}]        <= mxu_d_lo;
        vreg[{mxu_wave, mxu_rd | 4'd1}] <= mxu_d_hi;
      end

      // scoreboard: set at issue, clear at completion
      for (int w = 0; w < NWAVES; w++) begin
        logic [15:0] s_set, s_clr, v_set, v_clr;
        logic [7:0]  n_go, n_done;
        {s_set, s_clr, v_set, v_clr} = '0;
        n_go   = 8'(f_valid && WW'(w) == f_wave && (lsu_go || mxu_go || fma_go));
        n_done = 8'(lsu_done && WW'(w) == lsu_wave) + 8'(fma_done && WW'(w) == fma_wave) +
                 8'(mxu_done && WW'(w) == mxu_wave);
        if (f_valid && WW'(w) == f_wave) begin
          if (lsu_go && !lsu_we_c && lsu_wide_c)  v_set[rd] = 1'b1;
          if (lsu_go && !lsu_we_c && !lsu_wide_c && rd != 4'd0) s_set[rd] = 1'b1;
          if (fma_go) v_set[rd] = 1'b1;
          if (mxu_go) begin
            v_set[{rd[3:1], 1'b0}] = 1'b1;
            v_set[{rd[3:1], 1'b1}] = 1'b1;
          end
        end
        if (lsu_done && WW'(w) == lsu_wave && lsu_isload) begin
          if (lsu_isvec) v_clr[lsu_rd] = 1'b1;
          else           s_clr[lsu_rd] = 1'b1;
        end
        if (fma_done && WW'(w) == fma_wave) v_clr[fma_rd] = 1'b1;
        if (mxu_done && WW'(w) == mxu_wave) begin
          v_clr[mxu_rd]         = 1'b1;
          v_clr[mxu_rd | 4'd1]  = 1'b1;
        end
        spend[w] <= (spend[w] & ~s_clr) | s_set;
        vpend[w] <= (vpend[w] & ~v_clr) | v_set;
        outst[w] <= outst[w] + n_go - n_done;
      end

      if (bar_release) at_bar <= '0;

      if (all_idle) begin
        running <= 1'b0;
        done    <= 1'b1;
      end
    end
  end
endmodule
