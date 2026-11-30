// Unit testbench for tcu_mxu: runs one MMA per vector and prints the result.
// Input: 33 hex words per vector (8 words A, 8 words B, 16 words C, kind).
module tb_mxu;
  localparam int MAXN = 20000;
  logic [31:0]  vec [0:33*MAXN-1];
  logic         clk = 0, rst = 1, start = 0, busy, done;
  logic [2:0]   kind;
  logic [255:0] a, b, c_lo, c_hi, d_lo, d_hi;
  int           n, fd;
  string        in_f, out_f;

  tcu_mxu dut (.*);
  always #1 clk = ~clk;

  initial begin
    if (!$value$plusargs("in=%s", in_f) || !$value$plusargs("out=%s", out_f) ||
        !$value$plusargs("n=%d", n)) $fatal(1, "need +in +out +n");
    $readmemh(in_f, vec);
    fd = $fopen(out_f, "w");
    @(negedge clk) rst = 0;
    for (int v = 0; v < n; v++) begin
      for (int i = 0; i < 8; i++) begin
        a[32*i +: 32]    = vec[33*v + i];
        b[32*i +: 32]    = vec[33*v + 8 + i];
        c_lo[32*i +: 32] = vec[33*v + 16 + i];
        c_hi[32*i +: 32] = vec[33*v + 24 + i];
      end
      kind  = vec[33*v + 32][2:0];
      start = 1;
      @(negedge clk) start = 0;
      while (!done) @(negedge clk);
      for (int i = 0; i < 8; i++) $fwrite(fd, "%h ", d_lo[32*i +: 32]);
      for (int i = 0; i < 8; i++) $fwrite(fd, "%h ", d_hi[32*i +: 32]);
      $fwrite(fd, "\n");
      @(negedge clk);
    end
    $fclose(fd);
    $finish;
  end
endmodule
