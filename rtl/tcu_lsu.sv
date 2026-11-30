// Global load/store unit. One outstanding transaction; valid/ready request
// channel, response channel acknowledges every request (loads and stores).
// Wide requests move LANES consecutive words; narrow requests move one word in lane 0.
module tcu_lsu #(
  parameter int LANES = 8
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
  output logic                busy,
  output logic                done,     // response arrived this cycle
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
  localparam logic [1:0] S_IDLE = 2'd0, S_REQ = 2'd1, S_WAIT = 2'd2;

  logic [1:0] state;

  always_ff @(posedge clk) begin
    if (rst) begin
      state <= S_IDLE;
    end else begin
      case (state)
        S_IDLE: if (start) begin
          mem_req_we    <= we;
          mem_req_wide  <= wide;
          mem_req_addr  <= addr;
          mem_req_wdata <= wdata;
          mem_req_wmask <= wide ? wmask : {{(LANES-1){1'b0}}, 1'b1};
          state         <= S_REQ;
        end
        S_REQ:  if (mem_req_ready)  state <= S_WAIT;
        S_WAIT: if (mem_resp_valid) state <= S_IDLE;
        default: state <= S_IDLE;
      endcase
    end
  end

  assign mem_req_valid = (state == S_REQ);
  assign busy          = (state != S_IDLE);
  assign done          = (state == S_WAIT) && mem_resp_valid;
  assign rdata         = mem_resp_rdata;
endmodule
