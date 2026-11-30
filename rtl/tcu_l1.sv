// Compute-unit L1 data cache, between the memory arbiter and the global
// memory port. Direct-mapped, lines of LANES words with per-word valid bits
// (wide accesses may start anywhere, so they can touch two lines).
//
//   read hit   data captured at accept time, returned in request order
//   read miss  forwarded; fills the cache when it returns, unless a write to
//              the same sets was accepted meanwhile (its data would be stale)
//   write      write-through, no allocate; updates words already present and
//              is acknowledged early (everything behind it in this CU's
//              order observes it, and memory applies writes in order)
//
// Responses leave strictly in request order through a completion queue, so
// the arbiter above can keep routing them with a FIFO. A second FIFO matches
// downstream responses (also in order) to queue entries.
module tcu_l1 #(
  parameter int LANES = 8,
  parameter int SETS  = 64,
  parameter int DEPTH = 16     // completion queue: >= requests the CU keeps in flight
) (
  input  logic                clk,
  input  logic                rst,
  // upstream (memory arbiter)
  input  logic                up_valid,
  output logic                up_ready,
  input  logic                up_we,
  input  logic                up_wide,
  input  logic [31:0]         up_addr,
  input  logic [LANES*32-1:0] up_wdata,
  input  logic [LANES-1:0]    up_wmask,
  output logic                up_resp_valid,
  output logic [LANES*32-1:0] up_resp_rdata,
  // downstream (global memory)
  output logic                dn_valid,
  input  logic                dn_ready,
  output logic                dn_we,
  output logic                dn_wide,
  output logic [31:0]         dn_addr,
  output logic [LANES*32-1:0] dn_wdata,
  output logic [LANES-1:0]    dn_wmask,
  input  logic                dn_resp_valid,
  input  logic [LANES*32-1:0] dn_resp_rdata,
  output logic [31:0]         hits,
  output logic                idle      // nothing queued or downstream
);
  localparam int VW = LANES * 32;
  localparam int LG = $clog2(LANES);
  localparam int SW = $clog2(SETS);
  localparam int TW = 32 - LG - SW;
  localparam int QW = $clog2(DEPTH);
  localparam int FD = 2 * DEPTH;           // writes ack early, so more can be downstream
  localparam int FW = $clog2(FD);

  // ---------------------------------------------------------------- cache arrays
  logic [TW-1:0]    tag  [0:SETS-1];
  logic [LANES-1:0] vld  [0:SETS-1];
  logic [VW-1:0]    line [0:SETS-1];

  /* verilator lint_off UNUSEDSIGNAL */  // each helper uses one address field
  function automatic logic [SW-1:0] set_of(input logic [31:0] a);
    return a[LG +: SW];
  endfunction

  function automatic logic [TW-1:0] tag_of(input logic [31:0] a);
    return a[31 -: TW];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---------------------------------------------------------------- lookup
  logic          hit, need_fwd;
  logic [VW-1:0] hit_data;

  always_comb begin : lookup
    logic [31:0]   wa;
    logic [LG-1:0] off;
    logic          all;
    all      = 1'b1;
    hit_data = '0;
    for (int i = 0; i < LANES; i++) begin
      if (up_wide || i == 0) begin
        wa  = up_addr + 32'(i);
        off = wa[LG-1:0];
        if (tag[set_of(wa)] == tag_of(wa) && vld[set_of(wa)][off])
          hit_data[32*i +: 32] = line[set_of(wa)][32*off +: 32];
        else
          all = 1'b0;
      end
    end
    hit      = !up_we && all;
    need_fwd = !hit;
  end

  // ---------------------------------------------------------------- queues
  logic [VW-1:0]    q_data   [0:DEPTH-1];
  logic [31:0]      q_addr   [0:DEPTH-1];
  logic [DEPTH-1:0] q_ready, q_wide, q_miss, q_nofill;
  logic [QW-1:0]    head, tail;
  logic [QW:0]      count;

  logic [QW-1:0]    f_idx [0:FD-1];
  logic [FD-1:0]    f_wr;
  logic [FW-1:0]    fhead, ftail;
  logic [FW:0]      fcount;

  logic room, accept, pop, dn_take;

  assign room     = count < (QW+1)'(DEPTH) && fcount < (FW+1)'(FD);
  assign dn_valid = up_valid && need_fwd && room;
  assign dn_we    = up_we;
  assign dn_wide  = up_wide;
  assign dn_addr  = up_addr;
  assign dn_wdata = up_wdata;
  assign dn_wmask = up_wmask;
  assign up_ready = room && (!need_fwd || dn_ready);
  assign accept   = up_valid && up_ready;
  assign dn_take  = accept && need_fwd;

  assign up_resp_valid = count != '0 && q_ready[head];
  assign up_resp_rdata = q_data[head];
  assign pop           = up_resp_valid;
  assign idle          = count == '0 && fcount == '0;

  // Do two accesses touch a common set? (each touches its first line and,
  // if wide, the next one)
  function automatic logic sets_overlap(input logic [31:0] a, input logic aw,
                                        input logic [31:0] b, input logic bw);
    logic [SW-1:0] a0, a1, b0, b1;
    a0 = set_of(a);
    a1 = set_of(a + 32'(LANES));
    b0 = set_of(b);
    b1 = set_of(b + 32'(LANES));
    return (a0 == b0) || (aw && a1 == b0) || (bw && a0 == b1) || (aw && bw && a1 == b1);
  endfunction

  // ---------------------------------------------------------------- downstream response
  logic [QW-1:0] r_idx;
  logic          r_fill;

  assign r_idx  = f_idx[fhead];
  assign r_fill = dn_resp_valid && !f_wr[fhead] && !q_nofill[r_idx] &&
                  !(accept && up_we && sets_overlap(q_addr[r_idx], q_wide[r_idx], up_addr, up_wide));

  always_ff @(posedge clk) begin
    if (rst) begin
      head   <= '0;
      tail   <= '0;
      count  <= '0;
      fhead  <= '0;
      ftail  <= '0;
      fcount <= '0;
      hits   <= '0;
      for (int s = 0; s < SETS; s++) vld[s] <= '0;
    end else begin
      // fill from a returning read miss
      if (r_fill) begin
        logic [31:0]   wa;
        logic [LG-1:0] off;
        logic [SW-1:0] st;
        logic [TW-1:0]    t_tag [0:1];
        logic [LANES-1:0] t_vld [0:1];
        logic [VW-1:0]    t_line [0:1];
        logic [SW-1:0]    t_set [0:1];
        for (int j = 0; j < 2; j++) begin
          wa        = q_addr[r_idx] + 32'(j * LANES);
          t_set[j]  = set_of(wa);
          t_tag[j]  = tag_of(wa);
          t_vld[j]  = (tag[set_of(wa)] == tag_of(wa)) ? vld[set_of(wa)] : '0;
          t_line[j] = line[set_of(wa)];
        end
        for (int i = 0; i < LANES; i++) begin
          if (q_wide[r_idx] || i == 0) begin
            wa  = q_addr[r_idx] + 32'(i);
            off = wa[LG-1:0];
            st  = set_of(wa);
            for (int j = 0; j < 2; j++)
              if (st == t_set[j] && tag_of(wa) == t_tag[j]) begin
                t_vld[j][off]          = 1'b1;
                t_line[j][32*off +: 32] = dn_resp_rdata[32*i +: 32];
              end
          end
        end
        for (int j = 0; j < 2; j++) begin
          tag[t_set[j]]  <= t_tag[j];
          vld[t_set[j]]  <= t_vld[j];
          line[t_set[j]] <= t_line[j];
        end
      end

      // write-through: update words that are present
      if (accept && up_we) begin
        logic [31:0]   wa;
        logic [LG-1:0] off;
        for (int i = 0; i < LANES; i++) begin
          wa  = up_addr + 32'(i);
          off = wa[LG-1:0];
          if ((up_wide ? up_wmask[i] : (i == 0)) && tag[set_of(wa)] == tag_of(wa)) begin
            vld[set_of(wa)][off]           <= 1'b1;
            line[set_of(wa)][32*off +: 32] <= up_wdata[32*i +: 32];
          end
        end
        // in-flight misses to the same sets must not fill stale data
        for (int e = 0; e < DEPTH; e++)
          if (q_miss[e] && !q_ready[e] && sets_overlap(q_addr[e], q_wide[e], up_addr, up_wide))
            q_nofill[e] <= 1'b1;
      end

      // completion queue
      if (accept) begin
        q_ready[tail]  <= !need_fwd || up_we;
        q_data[tail]   <= hit ? hit_data : '0;
        q_addr[tail]   <= up_addr;
        q_wide[tail]   <= up_wide;
        q_miss[tail]   <= need_fwd && !up_we;
        q_nofill[tail] <= 1'b0;
        tail           <= (tail == QW'(DEPTH - 1)) ? '0 : tail + 1'b1;
        if (hit) hits <= hits + 32'd1;
      end
      if (dn_take) begin
        f_idx[ftail] <= tail;
        f_wr[ftail]  <= up_we;
        ftail        <= (ftail == FW'(FD - 1)) ? '0 : ftail + 1'b1;
      end
      if (dn_resp_valid) begin
        if (!f_wr[fhead]) begin
          q_data[r_idx]  <= dn_resp_rdata;
          q_ready[r_idx] <= 1'b1;
        end
        fhead <= (fhead == FW'(FD - 1)) ? '0 : fhead + 1'b1;
      end
      if (pop) head <= (head == QW'(DEPTH - 1)) ? '0 : head + 1'b1;
      count  <= count + (QW+1)'(accept) - (QW+1)'(pop);
      fcount <= fcount + (FW+1)'(dn_take) - (FW+1)'(dn_resp_valid);
    end
  end
endmodule
