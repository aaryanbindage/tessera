// Unit testbench for tcu_fma (pipelined, latency 7) and tcu_fpu (combinational):
// reads (a, b, c) triples, issues one per cycle, writes every output.
// Plusargs: +in=<hex, 3 words per vector> +out=<file> +n=<vectors>
module tb_fpu;
  localparam int MAXN = 400000;
  localparam int LAT  = 7;

  logic [31:0] a, b, c, y, min_y, max_y, cvt_if_y, cvt_fi_y;
  logic        lt, eq, clk = 0;

  tcu_fma u_fma (.clk, .a, .b, .c, .y);
  tcu_fpu u_fpu (.a, .b, .min_y, .max_y, .lt, .eq, .cvt_if_y, .cvt_fi_y);

  always #1 clk = ~clk;

  logic [31:0] vec [0:3*MAXN-1];
  logic [31:0] fma_out [0:MAXN-1];
  string       comb_out [0:MAXN-1];
  string       in_f, out_f;
  int          n, fd;

  initial begin
    if (!$value$plusargs("in=%s", in_f) || !$value$plusargs("out=%s", out_f) ||
        !$value$plusargs("n=%d", n)) begin
      $display("FPU_ERROR missing plusargs");
      $finish;
    end
    $readmemh(in_f, vec);
    for (int i = 0; i < n + LAT; i++) begin
      @(negedge clk);
      if (i >= LAT) fma_out[i-LAT] = y;   // result of the vector issued LAT cycles ago
      if (i < n) begin
        a = vec[3*i];
        b = vec[3*i+1];
        c = vec[3*i+2];
        #0.1;
        comb_out[i] = $sformatf("%08x %08x %b %b %08x %08x", min_y, max_y, lt, eq, cvt_if_y, cvt_fi_y);
      end
    end
    fd = $fopen(out_f, "w");
    for (int i = 0; i < n; i++) $fdisplay(fd, "%08x %s", fma_out[i], comb_out[i]);
    $fclose(fd);
    $display("FPU_DONE %0d", n);
    $finish;
  end
endmodule
