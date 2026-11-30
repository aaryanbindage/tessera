// Global load/store unit. Pipelined: accepts a new request every cycle while
// up to DEPTH transactions are outstanding. The memory returns responses in
// request order (stores are acknowledged too), so a FIFO of tags is enough to
// route each response back to its wave and register.
// Wide requests move LANES consecutive words; narrow requests move one word in lane 0.
module tcu_lsu #(
  parameter int LANES = 8,
  parameter int DEPTH = 4,
  parameter int TAGW  = 8
) (
  input  logic                clk,
  input  logic                rst,
  // from the core
  input  logic                start,
  input  logic                we,
  input  logic                wide,
  input  logic [31:0]         addr,
  input  logic [LANES*32-1:0] wdata,
  input  logic [LANES-1:0]    wmask,
  input  logic [TAGW-1:0]     tag,
  output logic                can_accept,
  output logic                idle,
  output logic                done,       // a response arrived this cycle
  output logic [TAGW-1:0]     done_tag,
  output logic [LANES*32-1:0] rdata,
  // to memory
  output logic                mem_req_valid,
  input  logic                mem_req_ready,
  output logic                mem_req_we,
  output logic                mem_req_wide,
  output logic [31:0]         mem_req_addr,
  output logic [LANES*32-1:0] mem_req_wdata,
  output logic [LANES-1:0]    mem_req_wmask,
  input  logic                mem_resp_valid,
  input  logic [LANES*32-1:0] mem_resp_rdata
);
  localparam int PW = (DEPTH > 1) ? $clog2(DEPTH) : 1;

  logic [TAGW-1:0] tags [0:DEPTH-1];
  logic [PW-1:0]   head, tail;
  logic [PW:0]     count;
  logic            push, pop;

  // The request register drains when the memory takes it, so a new request
  // can enter in the same cycle.
  assign can_accept = (!mem_req_valid || mem_req_ready) && (count < (PW+1)'(DEPTH));
  assign push       = start && can_accept;
  assign pop        = mem_resp_valid;
  assign done       = mem_resp_valid;
  assign done_tag   = tags[head];
  assign rdata      = mem_resp_rdata;
  assign idle       = (count == 0) && !mem_req_valid;

  always_ff @(posedge clk) begin
    if (rst) begin
      mem_req_valid <= 1'b0;
      head          <= '0;
      tail          <= '0;
      count         <= '0;
    end else begin
      if (mem_req_valid && mem_req_ready) mem_req_valid <= 1'b0;
      if (push) begin
        mem_req_valid <= 1'b1;
        mem_req_we    <= we;
        mem_req_wide  <= wide;
        mem_req_addr  <= addr;
        mem_req_wdata <= wdata;
        mem_req_wmask <= wide ? wmask : {{(LANES-1){1'b0}}, 1'b1};
        tags[tail]    <= tag;
        tail          <= (tail == PW'(DEPTH - 1)) ? '0 : tail + 1'b1;
      end
      if (pop) head <= (head == PW'(DEPTH - 1)) ? '0 : head + 1'b1;
      count <= count + (PW+1)'(push) - (PW+1)'(pop);
    end
  end

`ifdef FORMAL
  // ---------------------------------------------------------------- formal properties
  // Proven by k-induction with SymbiYosys (formal/lsu.sby). Environment: the
  // memory only responds to requests it has accepted.
  logic f_init = 1'b1;
  always_ff @(posedge clk) f_init <= 1'b0;
  always_comb if (f_init) assume(rst);

  logic [PW+1:0] f_mem_out = '0;   // accepted by memory, not yet answered
  always_ff @(posedge clk)
    if (rst) f_mem_out <= '0;
    else     f_mem_out <= f_mem_out + (PW+2)'(mem_req_valid && mem_req_ready) - (PW+2)'(mem_resp_valid);
  always_comb assume(!mem_resp_valid || f_mem_out != '0);

  // Structural invariants.
  always_comb if (!f_init) begin
    assert(count <= (PW+1)'(DEPTH));
    assert(int'(head) < DEPTH && int'(tail) < DEPTH);
    assert(int'(tail) == (int'(head) + int'(count)) % DEPTH);
    assert(int'(count) == int'(f_mem_out) + int'(mem_req_valid));  // every in-flight op has a tag
    assert(!done || count != '0);
    assert(!idle || count == '0);
  end

  // valid/ready: a stalled request holds its value; a new request carries its operands.
  logic                f_stall, f_new, f_we, f_wide;
  logic [31:0]         f_addr;
  logic [LANES*32-1:0] f_wdata;
  logic [LANES-1:0]    f_wmask;
  always_ff @(posedge clk) begin
    f_stall <= !rst && mem_req_valid && !mem_req_ready;
    f_new   <= !rst && push;
    {f_we, f_wide, f_addr, f_wdata} <= push ? {we, wide, addr, wdata}
                                            : {mem_req_we, mem_req_wide, mem_req_addr, mem_req_wdata};
    f_wmask <= push ? (wide ? wmask : {{(LANES-1){1'b0}}, 1'b1}) : mem_req_wmask;
  end
  always_comb if (!f_init && (f_stall || f_new)) begin
    assert(mem_req_valid);
    assert({mem_req_we, mem_req_wide, mem_req_addr, mem_req_wdata, mem_req_wmask} ==
           {f_we, f_wide, f_addr, f_wdata, f_wmask});
  end

  // Ordering: follow one arbitrarily chosen request through the queue; its
  // response must carry its tag.
  (* anyseq *) logic f_mark;
  logic            f_track = 1'b0;
  logic [PW:0]     f_ahead;       // requests in front of the tracked one
  logic [TAGW-1:0] f_tag;
  always_ff @(posedge clk) begin
    if (rst) f_track <= 1'b0;
    else if (f_track) begin
      if (pop) begin
        if (f_ahead == '0) f_track <= 1'b0;
        f_ahead <= f_ahead - 1'b1;
      end
    end else if (push && f_mark) begin
      f_track <= 1'b1;
      f_tag   <= tag;
      f_ahead <= count - (PW+1)'(pop);
    end
  end
  always_comb if (!f_init && f_track) begin
    assert(f_ahead < count);
    assert(tags[(int'(head) + int'(f_ahead)) % DEPTH] == f_tag);
    if (pop && f_ahead == '0) assert(done_tag == f_tag);
  end

  always_comb if (!f_init) begin
    cover(count == (PW+1)'(DEPTH));
    cover(f_track && pop && f_ahead == '0 && count == (PW+1)'(DEPTH));
  end
`endif
endmodule
