// =============================================================================
// ivu_top.sv - Integrity Verification Unit
// -----------------------------------------------------------------------------
// Sits between weight memory and the compute array. Weights stream in on an
// AXI4-Stream slave (TLAST = end of block), a tag is computed per block (CRC-32 or
// SipHash-2-4) and compared with the reference tag in trusted storage, and the
// weights leave on an AXI4-Stream master.
//
//  Forwarding modes (CTRL.FWD)
//    0 cut-through       : words leave as soon as they arrive; the verdict comes after
//                          the block has already been used (detect-after-use)
//    1 store-and-forward : a block leaves only after its verdict; with CTRL.DROP_BAD a
//                          failed block is discarded and never reaches compute
//
//  Register map (AXI4-Lite, 32-bit)
//    0x00 CTRL    [0] EN  [1] MODE (0 CRC-32, 1 SipHash)  [2] FWD  [3] KEY_LOCK (set-only)
//                 [4] HALT_EN  [5] DROP_BAD  [8] CLR (self-clearing: block index + counters)
//    0x04 BLKSZ   [15:0] block size in 64-bit words (8..512 = 64 B..4 KB), reset 8
//    0x08 STATUS  [0] BUSY (RO) [1] FAIL (W1C) [2] HALT (W1C) [3] KEY_LOCKED (RO)
//    0x0C OK_CNT  0x10 BAD_CNT  0x14 LAST_BAD_IDX  0x18 ID  0x1C BLK_IDX   (RO)
//    0x20..0x2C KEY0..KEY3  write-only; ignored once KEY_LOCK is set; read as 0
//    other addresses -> SLVERR
//
//  Trusted tag port: private write port into the reference-tag SRAM (not on AXI).
//  Alarms: integrity_fail (1-cycle pulse per bad block), halt_trading (sticky).
//  A block is bad if its tag mismatches OR its length differs from BLKSZ.
//  Change MODE/FWD/BLKSZ only while STATUS.BUSY = 0.
//
//  Bug injection (to show the testbench catches real bugs; see scripts/bugs.py):
//    +define+BUG_KEY_READABLE  KEY0..3 read back over AXI4-Lite
//    +define+BUG_LOCK_BYPASS   key writes still accepted after KEY_LOCK
//    +define+BUG_SF_EARLY      store-and-forward releases words before the verdict
//    +define+BUG_NO_LEN_CHECK  blocks of the wrong length are not flagged
// =============================================================================
`timescale 1ns/1ps

module ivu_top #(
  parameter int          FIFO_DEPTH = 1024,          // words; >= 2 blocks for full rate
  parameter int          TAG_DEPTH  = 256,           // blocks
  parameter int          VQ_DEPTH   = 8,             // verdicts held for store-and-forward
  parameter logic [31:0] ID_VALUE   = 32'h1F00_0001,
  localparam int         FA = $clog2(FIFO_DEPTH),
  localparam int         TA = $clog2(TAG_DEPTH),
  localparam int         VA = $clog2(VQ_DEPTH)
) (
  input  logic          clk,
  input  logic          rst_n,
  // ---------------- weights in (AXI4-Stream slave)
  input  logic [63:0]   s_axis_tdata,
  input  logic          s_axis_tvalid,
  output logic          s_axis_tready,
  input  logic          s_axis_tlast,
  // ---------------- weights out (AXI4-Stream master)
  output logic [63:0]   m_axis_tdata,
  output logic          m_axis_tvalid,
  input  logic          m_axis_tready,
  output logic          m_axis_tlast,
  // ---------------- configuration (AXI4-Lite slave)
  input  logic [7:0]    awaddr,
  input  logic          awvalid,
  output logic          awready,
  input  logic [31:0]   wdata,
  input  logic [3:0]    wstrb,
  input  logic          wvalid,
  output logic          wready,
  output logic [1:0]    bresp,
  output logic          bvalid,
  input  logic          bready,
  input  logic [7:0]    araddr,
  input  logic          arvalid,
  output logic          arready,
  output logic [31:0]   rdata,
  output logic [1:0]    rresp,
  output logic          rvalid,
  input  logic          rready,
  // ---------------- trusted reference-tag port
  input  logic          tag_we,
  input  logic [TA-1:0] tag_addr,
  input  logic [63:0]   tag_wdata,
  // ---------------- alarms
  output logic          integrity_fail,
  output logic          halt_trading,
  // ---------------- observability (verdict stream, for the testbench)
  output logic          verdict_valid,
  output logic          verdict_bad,
  output logic [15:0]   verdict_idx
);

  localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10;

  // ===========================================================================
  // Configuration registers
  // ===========================================================================
  logic         en, mode, fwd, key_locked, halt_en, drop_bad;
  logic [15:0]  blk_words;
  logic         fail_q, halt_q;
  logic [31:0]  ok_cnt, bad_cnt;
  logic [15:0]  last_bad_idx, blk_idx;
  logic [127:0] key;
  logic         busy;

  // ---------------- AXI4-Lite write channel (AW and W in either order) -------
  logic       aw_full, w_full;
  logic [7:0] aw_q;
  logic [31:0] wd_q;
  logic [3:0] ws_q;
  logic       wr_fire, clr_pulse;
  assign awready = ~aw_full;
  assign wready  = ~w_full;
  assign wr_fire = aw_full & w_full & ~bvalid;

  function automatic logic mapped(input logic [7:0] a);
    return (a <= 8'h2C) && (a[1:0] == 2'b00);
  endfunction

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      aw_full <= 0; w_full <= 0; aw_q <= 0; wd_q <= 0; ws_q <= 0; bvalid <= 0; bresp <= OKAY;
    end else begin
      if (awvalid && awready) begin aw_full <= 1; aw_q <= awaddr; end
      if (wvalid && wready)   begin w_full  <= 1; wd_q <= wdata; ws_q <= wstrb; end
      if (wr_fire) begin
        aw_full <= 0; w_full <= 0; bvalid <= 1;
        bresp   <= mapped(aw_q) ? OKAY : SLVERR;
      end else if (bvalid && bready) bvalid <= 0;
    end
  end

  // ---------------- register writes -----------------------------------------
  wire wr_ctrl   = wr_fire && aw_q == 8'h00 && ws_q[0];
  wire wr_blksz  = wr_fire && aw_q == 8'h04;
  wire wr_status = wr_fire && aw_q == 8'h08 && ws_q[0];
  wire wr_key    = wr_fire && aw_q >= 8'h20 && aw_q <= 8'h2C && aw_q[1:0] == 2'b00;
  assign clr_pulse = wr_fire && aw_q == 8'h00 && ws_q[1] && wd_q[8];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      en <= 0; mode <= 0; fwd <= 0; key_locked <= 0; halt_en <= 0; drop_bad <= 0;
      blk_words <= 16'd8; key <= '0;
    end else begin
      if (wr_ctrl) begin
        en <= wd_q[0]; mode <= wd_q[1]; fwd <= wd_q[2]; halt_en <= wd_q[4]; drop_bad <= wd_q[5];
        if (wd_q[3]) key_locked <= 1'b1;                       // set-only until reset
      end
      if (wr_blksz) begin
        if (ws_q[0]) blk_words[7:0]  <= wd_q[7:0];
        if (ws_q[1]) blk_words[15:8] <= wd_q[15:8];
      end
`ifdef BUG_LOCK_BYPASS
      if (wr_key)
`else
      if (wr_key && !key_locked)
`endif
        for (int b = 0; b < 4; b++)
          if (ws_q[b]) key[32 * aw_q[3:2] + 8 * b +: 8] <= wd_q[8 * b +: 8];
    end
  end

  // ===========================================================================
  // Input side: accept words, feed the active checker, buffer in the FIFO
  // ===========================================================================
  logic [64:0]  fifo [FIFO_DEPTH];                 // {last, data}
  logic [FA:0]  wp, rp;
  logic         fifo_full, fifo_empty;
  logic [15:0]  word_cnt;
  logic [VA+1:0] blocks_in_fifo;
  logic         sip_ready;
  logic         accept, in_first;

  assign fifo_full  = (wp[FA] != rp[FA]) && (wp[FA-1:0] == rp[FA-1:0]);
  assign fifo_empty = (wp == rp);
  assign in_first   = (word_cnt == 16'd0);
  assign s_axis_tready = en && !fifo_full && (mode ? sip_ready : 1'b1)
                         && (32'(blocks_in_fifo) < VQ_DEPTH - 1);
  assign accept     = s_axis_tvalid && s_axis_tready;

  // ---------------- checkers ----------------
  logic        crc_tv, sip_tv;
  logic [31:0] crc_tag;
  logic [63:0] sip_tag;

  crc32_core u_crc (
    .clk, .rst_n, .in_valid(accept && !mode), .in_data(s_axis_tdata),
    .in_first, .in_last(s_axis_tlast), .tag_valid(crc_tv), .tag(crc_tag));

  siphash24_core u_sip (
    .clk, .rst_n, .key, .in_valid(accept && mode), .in_data(s_axis_tdata),
    .in_last(s_axis_tlast), .in_ready(sip_ready), .tag_valid(sip_tv), .tag(sip_tag));

  // ---------------- block bookkeeping (one verdict in flight at a time) ------
  logic [15:0] p_idx;
  logic        p_len_ok;
  logic        pending;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      word_cnt <= 0; blk_idx <= 0; p_idx <= 0; p_len_ok <= 0; pending <= 0;
    end else begin
      if (verdict_valid) pending <= 1'b0;
      if (accept) begin
        if (s_axis_tlast) begin
          word_cnt <= 0;
          blk_idx  <= blk_idx + 16'd1;
          p_idx    <= blk_idx;
          p_len_ok <= (word_cnt + 16'd1 == blk_words);
          pending  <= 1'b1;
        end else begin
          word_cnt <= word_cnt + 16'd1;
        end
      end
      if (clr_pulse) blk_idx <= 0;
    end
  end

  // ---------------- verdict -------------------------------------------------
  logic [63:0] ref_tag [TAG_DEPTH];
  logic [63:0] ref_q;
  logic        match;

  always_ff @(posedge clk) if (tag_we) ref_tag[tag_addr] <= tag_wdata;

  assign ref_q         = ref_tag[p_idx[TA-1:0]];
  assign match         = mode ? (sip_tag == ref_q) : (crc_tag == ref_q[31:0]);
  assign verdict_valid = mode ? sip_tv : crc_tv;
`ifdef BUG_NO_LEN_CHECK
  assign verdict_bad   = !match || (32'(p_idx) >= TAG_DEPTH);
`else
  assign verdict_bad   = !match || !p_len_ok || (32'(p_idx) >= TAG_DEPTH);
`endif
  assign verdict_idx   = p_idx;
  assign integrity_fail = verdict_valid && verdict_bad;
  assign halt_trading  = halt_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ok_cnt <= 0; bad_cnt <= 0; last_bad_idx <= 0; fail_q <= 0; halt_q <= 0;
    end else begin
      if (wr_status) begin
        if (wd_q[1]) fail_q <= 1'b0;
        if (wd_q[2]) halt_q <= 1'b0;
      end
      if (verdict_valid) begin                       // placed after W1C: set wins
        if (verdict_bad) begin
          bad_cnt <= bad_cnt + 1; last_bad_idx <= p_idx; fail_q <= 1'b1;
          if (halt_en) halt_q <= 1'b1;
        end else begin
          ok_cnt <= ok_cnt + 1;
        end
      end
      if (clr_pulse) begin ok_cnt <= 0; bad_cnt <= 0; last_bad_idx <= 0; end
    end
  end

  // ---------------- verdict queue (store-and-forward only) -------------------
  logic         vq [VQ_DEPTH];
  logic [VA:0]  vq_wp, vq_rp;
  logic         vq_empty, vq_head_bad;
  assign vq_empty    = (vq_wp == vq_rp);
  assign vq_head_bad = vq[vq_rp[VA-1:0]];

  // ===========================================================================
  // Output side
  // ===========================================================================
  logic [64:0] head;
  logic        dropping, pop;
  assign head     = fifo[rp[FA-1:0]];
  assign dropping = fwd && !vq_empty && vq_head_bad && drop_bad && !fifo_empty;
`ifdef BUG_SF_EARLY
  assign m_axis_tvalid = !fifo_empty && !(fwd && !vq_empty && vq_head_bad && drop_bad);
`else
  assign m_axis_tvalid = !fifo_empty && (!fwd || (!vq_empty && !(vq_head_bad && drop_bad)));
`endif
  assign m_axis_tdata  = head[63:0];
  assign m_axis_tlast  = head[64];
  assign pop = dropping || (m_axis_tvalid && m_axis_tready);

  always_ff @(posedge clk) if (accept) fifo[wp[FA-1:0]] <= {s_axis_tlast, s_axis_tdata};
  always_ff @(posedge clk) if (verdict_valid && fwd) vq[vq_wp[VA-1:0]] <= verdict_bad;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wp <= 0; rp <= 0; vq_wp <= 0; vq_rp <= 0; blocks_in_fifo <= 0;
    end else begin
      if (accept) wp <= wp + 1'b1;
      if (pop)    rp <= rp + 1'b1;
      if (verdict_valid && fwd)          vq_wp <= vq_wp + 1'b1;
      if (pop && head[64] && fwd)        vq_rp <= vq_rp + 1'b1;
      blocks_in_fifo <= blocks_in_fifo + (accept && s_axis_tlast) - (pop && head[64]);
    end
  end

  assign busy = !fifo_empty || (word_cnt != 0) || pending;

  // ===========================================================================
  // AXI4-Lite read channel (keys are never readable)
  // ===========================================================================
  assign arready = ~rvalid;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rvalid <= 0; rdata <= 0; rresp <= OKAY;
    end else if (arvalid && arready) begin
      rvalid <= 1;
      rresp  <= mapped(araddr) ? OKAY : SLVERR;
      case (araddr)
        8'h00:   rdata <= {26'b0, drop_bad, halt_en, key_locked, fwd, mode, en};
        8'h04:   rdata <= {16'b0, blk_words};
        8'h08:   rdata <= {28'b0, key_locked, halt_q, fail_q, busy};
        8'h0C:   rdata <= ok_cnt;
        8'h10:   rdata <= bad_cnt;
        8'h14:   rdata <= {16'b0, last_bad_idx};
        8'h18:   rdata <= ID_VALUE;
        8'h1C:   rdata <= {16'b0, blk_idx};
`ifdef BUG_KEY_READABLE
        8'h20, 8'h24, 8'h28, 8'h2C: rdata <= key[32 * araddr[3:2] +: 32];
`endif
        default: rdata <= 32'h0;                     // includes KEY0..KEY3
      endcase
    end else if (rvalid && rready) begin
      rvalid <= 0;
    end
  end

endmodule
