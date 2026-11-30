// Round-robin arbiter: grants the first requester after the last one granted.
// The grant takes effect (and the priority rotates) when `accept` is high, so
// a consumer that can refuse (e.g. a memory not ready) keeps priority order.
// Used for wave selection and for the shared scratch.
module tcu_rrarb #(
  parameter int  N  = 4,
  localparam int SW = (N > 1) ? $clog2(N) : 1
) (
  input  logic          clk,
  input  logic          rst,
  input  logic [N-1:0]  req,
  input  logic          accept,
  output logic          valid,
  output logic [SW-1:0] sel,
  output logic [N-1:0]  gnt      // one-hot, only when valid && accept
);
  logic [SW-1:0] last;

  always_comb begin : pick
    /* verilator lint_off UNUSEDSIGNAL */
    int idx;
    /* verilator lint_on UNUSEDSIGNAL */
    valid = 1'b0;
    sel   = '0;
    for (int k = N; k >= 1; k--) begin
      idx = (int'(last) + k) % N;
      if (req[idx]) begin
        valid = 1'b1;
        sel   = SW'(idx);
      end
    end
  end

  assign gnt = (valid && accept) ? (N'(1) << sel) : '0;

  always_ff @(posedge clk) begin
    if (rst)                  last <= '0;
    else if (valid && accept) last <= sel;
  end

`ifdef FORMAL
  // ---------------------------------------------------------------- formal properties
  // Proven by k-induction (formal/rrarb.sby), for any request pattern.
  logic f_init = 1'b1;
  always_ff @(posedge clk) f_init <= 1'b0;
  always_comb if (f_init) assume(rst);

  localparam int CW = $clog2(N + 1) + 1;
  logic [CW-1:0] f_others [0:N-1];   // grants to others while i keeps requesting

  always_ff @(posedge clk)
    for (int i = 0; i < N; i++)
      if (rst || !req[i] || gnt[i]) f_others[i] <= '0;
      else if (|gnt)                f_others[i] <= f_others[i] + 1'b1;

  always_comb if (!f_init) begin
    assert(int'(last) < N);
    assert($countones(gnt) <= 1);
    assert((gnt & ~req) == '0);
    assert(valid == (|req));
    for (int i = 0; i < N; i++) begin
      // Each grant to another moves `last` strictly closer to i.
      assert(int'(f_others[i]) + (i - int'(last) - 1 + N) % N <= N - 1);
      // Starvation freedom: at most N-1 others are served before i.
      assert(int'(f_others[i]) <= N - 1);
    end
  end

  always_comb if (!f_init) cover(int'(f_others[0]) == N - 1 && gnt[0]);
`endif
endmodule
