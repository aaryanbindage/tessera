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
endmodule
