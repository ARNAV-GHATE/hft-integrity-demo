// =============================================================================
// ivu_sva.sv - IVU assertions (bound into ivu_top)
// -----------------------------------------------------------------------------
//  AXI4-Stream rules on both ports, key confidentiality and write-once lock,
//  store-and-forward release only after the verdict, dropped blocks never
//  appear on the output, halt on failure, FIFO safety.
// =============================================================================
`timescale 1ns/1ps

module ivu_sva (
  input logic         clk,
  input logic         rst_n,
  input logic [63:0]  s_axis_tdata,
  input logic         s_axis_tvalid,
  input logic         s_axis_tready,
  input logic         s_axis_tlast,
  input logic [63:0]  m_axis_tdata,
  input logic         m_axis_tvalid,
  input logic         m_axis_tready,
  input logic         m_axis_tlast,
  input logic         arvalid,
  input logic         arready,
  input logic [7:0]   araddr,
  input logic         rvalid,
  input logic [31:0]  rdata,
  input logic         wr_key,
  input logic         key_locked,
  input logic [127:0] key,
  input logic         fwd,
  input logic         drop_bad,
  input logic         halt_en,
  input logic         vq_empty,
  input logic         vq_head_bad,
  input logic         integrity_fail,
  input logic         halt_trading,
  input logic         verdict_valid,
  input logic         accept,
  input logic         pop,
  input logic         fifo_full,
  input logic         fifo_empty,
  input logic         p_len_ok
);
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  default clocking @(posedge clk); endclocking
  default disable iff (!rst_n);

  // ---------------- AXI4-Stream: output (IVU obligations)
  ap_m_hold   : assert property (m_axis_tvalid && !m_axis_tready |=> m_axis_tvalid)
    else `uvm_error("SVA", "SVA: m_axis TVALID dropped before TREADY")
  ap_m_stable : assert property (m_axis_tvalid && !m_axis_tready |=> $stable(m_axis_tdata) && $stable(m_axis_tlast))
    else `uvm_error("SVA", "SVA: m_axis TDATA/TLAST changed while stalled")
  // ---------------- AXI4-Stream: input (our driver's obligations)
  ap_s_hold   : assert property (s_axis_tvalid && !s_axis_tready |=> s_axis_tvalid)
    else `uvm_error("SVA", "SVA: s_axis TVALID dropped before TREADY")
  ap_s_stable : assert property (s_axis_tvalid && !s_axis_tready |=> $stable(s_axis_tdata) && $stable(s_axis_tlast))
    else `uvm_error("SVA", "SVA: s_axis TDATA/TLAST changed while stalled")

  // ---------------- key confidentiality and integrity
  ap_key_unreadable : assert property (arvalid && arready && araddr >= 8'h20 && araddr <= 8'h2F |=> rdata == 32'h0)
    else `uvm_error("SVA", "SVA: key material returned on an AXI4-Lite read")
  ap_lock_sticky    : assert property (key_locked |=> key_locked)
    else `uvm_error("SVA", "SVA: KEY_LOCK cleared without reset")
  ap_key_frozen     : assert property (key_locked |=> $stable(key))
    else `uvm_error("SVA", "SVA: key changed after KEY_LOCK")

  // ---------------- forwarding policy
  ap_sf_after_verdict : assert property (fwd && m_axis_tvalid |-> !vq_empty)
    else `uvm_error("SVA", "SVA: store-and-forward released a block before its verdict")
  ap_drop_never_out   : assert property (fwd && drop_bad && !vq_empty && vq_head_bad |-> !m_axis_tvalid)
    else `uvm_error("SVA", "SVA: a failed block was forwarded with DROP_BAD set")

  // ---------------- alarms
  ap_fail_is_verdict : assert property (integrity_fail |-> verdict_valid)
    else `uvm_error("SVA", "SVA: integrity_fail without a verdict")
  ap_halt            : assert property (integrity_fail && halt_en |=> halt_trading)
    else `uvm_error("SVA", "SVA: halt_trading not raised after a failure")

  // ---------------- FIFO safety
  ap_no_overflow  : assert property (accept |-> !fifo_full)
    else `uvm_error("SVA", "SVA: FIFO overflow")
  ap_no_underflow : assert property (pop |-> !fifo_empty)
    else `uvm_error("SVA", "SVA: FIFO underflow")

  // ---------------- cover the interesting cases
  cp_detect_after_use : cover property (!fwd && integrity_fail);      // cut-through window
  cp_drop             : cover property (pop && !m_axis_tvalid);       // a word discarded
  cp_key_write_locked : cover property (wr_key && key_locked);
  cp_len_error        : cover property (verdict_valid && !p_len_ok);
  cp_out_backpressure : cover property (m_axis_tvalid && !m_axis_tready);
  cp_in_stall         : cover property (s_axis_tvalid && !s_axis_tready);
endmodule

bind ivu_top ivu_sva u_ivu_sva (
  .clk, .rst_n,
  .s_axis_tdata, .s_axis_tvalid, .s_axis_tready, .s_axis_tlast,
  .m_axis_tdata, .m_axis_tvalid, .m_axis_tready, .m_axis_tlast,
  .arvalid, .arready, .araddr, .rvalid, .rdata,
  .wr_key, .key_locked, .key, .fwd, .drop_bad, .halt_en,
  .vq_empty, .vq_head_bad, .integrity_fail, .halt_trading, .verdict_valid,
  .accept, .pop, .fifo_full, .fifo_empty, .p_len_ok
);
