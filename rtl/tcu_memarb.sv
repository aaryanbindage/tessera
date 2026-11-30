// Round-robin arbiter that shares one global memory port among NQUAD
// requesters. The memory answers in request order, so a FIFO of requester ids
// routes each response back. The caller muxes request data with `sel`.
module tcu_memarb #(
  parameter int NQUAD = 4,
  parameter int DEPTH = 8,   // max requests in flight; must cover all requesters' queues
  localparam int QW   = (NQUAD > 1) ? $clog2(NQUAD) : 1
) (
  input  logic             clk,
  input  logic             rst,
  input  logic [NQUAD-1:0] q_req_valid,
  output logic [NQUAD-1:0] q_req_ready,
  output logic [NQUAD-1:0] q_resp_valid,
  output logic [QW-1:0]    sel,
  output logic             mem_req_valid,
  input  logic             mem_req_ready,
  input  logic             mem_resp_valid
);
  localparam int RW = (DEPTH > 1) ? $clog2(DEPTH) : 1;

  logic [QW-1:0] last;
  logic [QW-1:0] route [0:DEPTH-1];
  logic [RW-1:0] head, tail;
  logic          fire;

  // First requester after the last one granted.
  always_comb begin : pick
    /* verilator lint_off UNUSEDSIGNAL */
    int idx;
    /* verilator lint_on UNUSEDSIGNAL */
    mem_req_valid = 1'b0;
    sel           = '0;
    for (int k = NQUAD; k >= 1; k--) begin
      idx = (int'(last) + k) % NQUAD;
      if (q_req_valid[idx]) begin
        mem_req_valid = 1'b1;
        sel           = QW'(idx);
      end
    end
  end

  assign fire         = mem_req_valid && mem_req_ready;
  assign q_req_ready  = fire ? (NQUAD'(1) << sel) : '0;
  assign q_resp_valid = mem_resp_valid ? (NQUAD'(1) << route[head]) : '0;

  always_ff @(posedge clk) begin
    if (rst) begin
      last <= '0;
      head <= '0;
      tail <= '0;
    end else begin
      if (fire) begin
        last        <= sel;
        route[tail] <= sel;
        tail        <= (tail == RW'(DEPTH - 1)) ? '0 : tail + 1'b1;
      end
      if (mem_resp_valid)
        head <= (head == RW'(DEPTH - 1)) ? '0 : head + 1'b1;
    end
  end

`ifdef FORMAL
  // ---------------------------------------------------------------- formal properties
  // Proven by k-induction with SymbiYosys (formal/memarb.sby).
  // Environment: requesters follow valid/ready and each has at most QDEPTH
  // requests queued or in flight (the LSU guarantees both, see tcu_lsu);
  // the memory only answers requests it accepted.
  localparam int QDEPTH = DEPTH / NQUAD;
  localparam int CW     = $clog2(DEPTH + 1) + 1;

  logic f_init = 1'b1;
  always_ff @(posedge clk) f_init <= 1'b0;
  always_comb if (f_init) assume(rst);

  logic [CW-1:0]    f_out [0:NQUAD-1];   // per requester: accepted, not answered
  logic [CW-1:0]    f_total;
  logic [NQUAD-1:0] f_wait;              // valid and not taken last cycle
  logic [CW-1:0]    f_others [0:NQUAD-1];// grants to others while waiting

  always_comb begin
    f_total = '0;
    for (int q = 0; q < NQUAD; q++) f_total = f_total + f_out[q];
  end

  always_ff @(posedge clk) begin
    for (int q = 0; q < NQUAD; q++) begin
      if (rst) begin
        f_out[q]    <= '0;
        f_others[q] <= '0;
      end else begin
        f_out[q] <= f_out[q] + CW'(q_req_ready[q]) - CW'(q_resp_valid[q]);
        if (!q_req_valid[q] || q_req_ready[q]) f_others[q] <= '0;
        else if (fire)                         f_others[q] <= f_others[q] + 1'b1;
      end
    end
    f_wait <= rst ? '0 : (q_req_valid & ~q_req_ready);
  end

  always_comb begin
    assume(!mem_resp_valid || f_total != '0);
    for (int q = 0; q < NQUAD; q++) begin
      if (f_wait[q]) assume(q_req_valid[q]);               // valid/ready: no withdrawal
      assume(int'(f_out[q]) + int'(q_req_valid[q]) <= QDEPTH);
    end
  end

  int f_cnt;
  always_comb if (!f_init) begin
    assert(int'(f_total) % DEPTH == (int'(tail) - int'(head) + DEPTH) % DEPTH);
    assert(int'(f_total) <= DEPTH);
    assert(int'(head) < DEPTH && int'(tail) < DEPTH);
    assert(int'(last) < NQUAD);
    assert($countones(q_req_ready) <= 1);
    assert((q_req_ready & ~q_req_valid) == '0);
    // The route FIFO holds exactly f_out[q] entries naming requester q.
    for (int q = 0; q < NQUAD; q++) begin
      f_cnt = 0;
      for (int i = 0; i < DEPTH; i++)
        if (i < int'(f_total) && route[(int'(head) + i) % DEPTH] == QW'(q)) f_cnt++;
      assert(f_cnt == int'(f_out[q]));
    end
    for (int q = 0; q < NQUAD; q++) begin
      // A response only goes to a requester that is owed one.
      if (q_resp_valid[q]) assert(f_out[q] != '0);
      // Fairness: at most NQUAD-1 other grants while a request waits. Each
      // such grant moves `last` strictly closer to q, so grants so far plus
      // the distance still to go never exceed NQUAD-1.
      assert(f_others[q] == '0 || f_wait[q]);
      assert(int'(f_others[q]) + (q - int'(last) - 1 + NQUAD) % NQUAD <= NQUAD - 1);
    end
  end

  // Routing: follow one arbitrarily chosen grant to its response.
  (* anyseq *) logic f_mark;
  logic          f_track = 1'b0;
  logic [CW-1:0] f_ahead;
  logic [QW-1:0] f_q;
  always_ff @(posedge clk) begin
    if (rst) f_track <= 1'b0;
    else if (f_track) begin
      if (mem_resp_valid) begin
        if (f_ahead == '0) f_track <= 1'b0;
        f_ahead <= f_ahead - 1'b1;
      end
    end else if (fire && f_mark) begin
      f_track <= 1'b1;
      f_q     <= sel;
      f_ahead <= f_total - CW'(mem_resp_valid);
    end
  end
  always_comb if (!f_init && f_track) begin
    assert(f_ahead < f_total);
    assert(route[(int'(head) + int'(f_ahead)) % DEPTH] == f_q);
    if (mem_resp_valid && f_ahead == '0) assert(q_resp_valid == (NQUAD'(1) << f_q));
  end

  always_comb if (!f_init) begin
    cover(int'(f_total) == DEPTH);
    cover(f_track && mem_resp_valid && f_ahead == '0 && f_q == QW'(NQUAD - 1));
    cover(int'(f_others[0]) == NQUAD - 1);
  end
`endif
endmodule
