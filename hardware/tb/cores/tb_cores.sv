// =============================================================================
// tb_cores.sv - Week 2 directed tests: CRC-32 and SipHash-2-4 cores vs DPI-C model
// -----------------------------------------------------------------------------
//   1. C reference self-test (official SipHash vector, CRC-32 check value)
//   2. Fixed blocks: all-zero, all-ones, counting bytes, single-bit patterns
//   3. 300 random blocks of 1..64 words, random keys, random input gaps
//   4. Back-to-back blocks with no gap (CRC must restart on in_first)
//   5. Cycle count per SipHash block == 2*W + 6
// =============================================================================
`timescale 1ns/1ps

module tb_cores;
  import "DPI-C" function int      ivu_ref_selftest();
  import "DPI-C" function void     ivu_crc_init();
  import "DPI-C" function void     ivu_crc_update64(input longint unsigned w);
  import "DPI-C" function int unsigned ivu_crc_final();
  import "DPI-C" function void     ivu_sip_init(input longint unsigned k0, input longint unsigned k1);
  import "DPI-C" function void     ivu_sip_update64(input longint unsigned m);
  import "DPI-C" function longint unsigned ivu_sip_final();

  logic clk = 0, rst_n = 0;
  always #2 clk = ~clk;

  // ---------------- DUTs ----------------
  logic        c_valid, c_first, c_last, c_tv;
  logic [63:0] c_data;
  logic [31:0] c_tag;
  crc32_core u_crc (.clk, .rst_n, .in_valid(c_valid), .in_data(c_data), .in_first(c_first),
                    .in_last(c_last), .tag_valid(c_tv), .tag(c_tag));

  logic         s_valid, s_last, s_ready, s_tv;
  logic [63:0]  s_data, s_tag;
  logic [127:0] key;
  siphash24_core u_sip (.clk, .rst_n, .key, .in_valid(s_valid), .in_data(s_data), .in_last(s_last),
                        .in_ready(s_ready), .tag_valid(s_tv), .tag(s_tag));

  int errors = 0, checks = 0;
  longint unsigned blk[$];

  task automatic run_crc(input bit gaps);
    int unsigned exp;
    ivu_crc_init();
    foreach (blk[i]) ivu_crc_update64(blk[i]);
    exp = ivu_crc_final();
    foreach (blk[i]) begin
      if (gaps) repeat ($urandom_range(0, 2)) @(posedge clk);
      c_valid <= 1; c_data <= blk[i]; c_first <= (i == 0); c_last <= (i == blk.size() - 1);
      @(posedge clk);
      c_valid <= 0;
    end
    @(posedge clk);                                       // tag_valid now visible
    while (!c_tv) @(posedge clk);
    checks++;
    if (c_tag !== exp) begin
      errors++; $display("CRC MISMATCH: %0d words exp %08h got %08h", blk.size(), exp, c_tag);
    end
  endtask

  task automatic run_sip(input bit gaps, output int cycles);
    longint unsigned exp;
    ivu_sip_init(key[63:0], key[127:64]);
    foreach (blk[i]) ivu_sip_update64(blk[i]);
    exp = ivu_sip_final();
    t_first = -1;
    foreach (blk[i]) begin
      if (gaps) repeat ($urandom_range(0, 2)) @(posedge clk);
      s_valid <= 1; s_data <= blk[i]; s_last <= (i == blk.size() - 1);
      do @(posedge clk); while (!s_ready);                // handshake happens on this edge
      s_valid <= 0;
    end
    while (!s_tv) @(posedge clk);
    @(posedge clk);
    cycles = t_tag - t_first;       // = block period: next block's first word is accepted then
    checks++;
    if (s_tag !== exp) begin
      errors++; $display("SIP MISMATCH: %0d words exp %016h got %016h", blk.size(), exp, s_tag);
    end
  endtask

  int cyc = 0;
  always @(posedge clk) cyc++;

  // Edge-sampled monitor (sees pre-edge values, like a UVM monitor):
  // cycles from the first word's handshake edge to the edge where tag_valid is seen.
  int t_first = -1, t_tag = -1, mcyc = 0;
  always @(posedge clk) begin
    mcyc++;
    if (s_valid && s_ready && t_first < 0) t_first = mcyc;
    if (s_tv) t_tag = mcyc;
  end

  task automatic fill(input int n, input int kind);
    blk.delete();
    for (int i = 0; i < n; i++)
      case (kind)
        0: blk.push_back(64'h0);
        1: blk.push_back('1);
        2: blk.push_back({8'(8*i+7), 8'(8*i+6), 8'(8*i+5), 8'(8*i+4), 8'(8*i+3), 8'(8*i+2), 8'(8*i+1), 8'(8*i)});
        3: blk.push_back(64'h1 << (i % 64));
        default: blk.push_back({$urandom(), $urandom()});
      endcase
  endtask

  initial begin
    int cyc_sip;
    c_valid = 0; c_first = 0; c_last = 0; c_data = 0;
    s_valid = 0; s_last = 0; s_data = 0;
    key = {64'h0F0E_0D0C_0B0A_0908, 64'h0706_0504_0302_0100};
    repeat (3) @(posedge clk); rst_n = 1; @(posedge clk);

    // 1. reference self-test
    checks++;
    if (ivu_ref_selftest() != 1) begin errors++; $display("C reference self-test FAILED"); end

    // 2. fixed patterns
    for (int kind = 0; kind < 4; kind++)
      foreach (sizes[s]) begin
        fill(sizes[s], kind);
        run_crc(0);
        run_sip(0, cyc_sip);
      end

    // 3. random blocks, random keys, random gaps
    for (int t = 0; t < 300; t++) begin
      fill($urandom_range(1, 64), 9);
      key = {$urandom(), $urandom(), $urandom(), $urandom()};
      run_crc(1);
      run_sip(1, cyc_sip);
    end

    // 4. back-to-back CRC blocks, no idle cycle between them
    for (int t = 0; t < 20; t++) begin
      fill($urandom_range(1, 16), 9);
      run_crc(0);
    end

    // 5. SipHash cycle count (no gaps): 2*W + 6
    foreach (sizes[s]) begin
      fill(sizes[s], 9);
      run_sip(0, cyc_sip);
      checks++;
      if (cyc_sip != 2 * sizes[s] + 6) begin
        errors++; $display("SIP CYCLES: %0d words took %0d, expected %0d", sizes[s], cyc_sip, 2*sizes[s]+6);
      end
    end

    $display("\n  tb_cores: %0d checks, %0d errors", checks, errors);
    if (errors == 0) $display("  ****  CORE TESTS PASSED  ****\n");
    else             $display("  ****  CORE TESTS FAILED  ****\n");
    $finish;
  end

  int sizes[5] = '{1, 2, 8, 32, 64};

endmodule
