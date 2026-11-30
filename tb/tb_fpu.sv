// Unit testbench for tcu_fpu: reads (a, b, c) triples, writes every output.
// Plusargs: +in=<hex, 3 words per vector> +out=<file> +n=<vectors>
module tb_fpu;
  logic [31:0] a, b, c, fma_y, min_y, max_y, cvt_if_y, cvt_fi_y;
  logic        lt, eq;

  tcu_fpu dut (.*);

  logic [31:0] vec [0:3*400000-1];
  string       in_f, out_f;
  int          n, fd;

  initial begin
    if (!$value$plusargs("in=%s", in_f) || !$value$plusargs("out=%s", out_f) ||
        !$value$plusargs("n=%d", n)) begin
      $display("FPU_ERROR missing plusargs");
      $finish;
    end
    $readmemh(in_f, vec);
    fd = $fopen(out_f, "w");
    for (int i = 0; i < n; i++) begin
      a = vec[3*i];
      b = vec[3*i+1];
      c = vec[3*i+2];
      #1;
      $fdisplay(fd, "%08x %08x %08x %b %b %08x %08x", fma_y, min_y, max_y, lt, eq, cvt_if_y, cvt_fi_y);
    end
    $fclose(fd);
    $display("FPU_DONE %0d", n);
    $finish;
  end
endmodule
