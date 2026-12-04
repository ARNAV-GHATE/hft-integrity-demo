// =============================================================================
// axil_protocol_sva.sv - AXI4-Lite protocol checker (black-box, port level)
// -----------------------------------------------------------------------------
// Slave-side properties are asserted (DUT obligations); master-side properties
// are also asserted here because the master is our own driver and a violation
// means the testbench itself is broken.
// =============================================================================
`timescale 1ns/1ps

module axil_protocol_sva #(parameter int AW = 8) (
  input logic          aclk,
  input logic          aresetn,
  input logic [AW-1:0] awaddr,
  input logic          awvalid,
  input logic          awready,
  input logic [31:0]   wdata,
  input logic [3:0]    wstrb,
  input logic          wvalid,
  input logic          wready,
  input logic [1:0]    bresp,
  input logic          bvalid,
  input logic          bready,
  input logic [AW-1:0] araddr,
  input logic          arvalid,
  input logic          arready,
  input logic [31:0]   rdata,
  input logic [1:0]    rresp,
  input logic          rvalid,
  input logic          rready
);

  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // Failures are reported through UVM so the test's error count (and the
  // regression) sees them on every simulator.
  default clocking @(posedge aclk); endclocking
  default disable iff (!aresetn);

  // ---------------- VALID must stay high until READY (all 5 channels) -------
  ap_aw_hold : assert property (awvalid && !awready |=> awvalid)
    else `uvm_error("SVA", $sformatf("AXI: AWVALID dropped before AWREADY"))
  ap_w_hold  : assert property (wvalid  && !wready  |=> wvalid)
    else `uvm_error("SVA", $sformatf("AXI: WVALID dropped before WREADY"))
  ap_ar_hold : assert property (arvalid && !arready |=> arvalid)
    else `uvm_error("SVA", $sformatf("AXI: ARVALID dropped before ARREADY"))
  ap_b_hold  : assert property (bvalid  && !bready  |=> bvalid)
    else `uvm_error("SVA", $sformatf("AXI: BVALID dropped before BREADY"))
  ap_r_hold  : assert property (rvalid  && !rready  |=> rvalid)
    else `uvm_error("SVA", $sformatf("AXI: RVALID dropped before RREADY"))

  // ---------------- Payload must be stable while VALID && !READY ------------
  ap_aw_stable : assert property (awvalid && !awready |=> $stable(awaddr))
    else `uvm_error("SVA", $sformatf("AXI: AWADDR changed while stalled"))
  ap_w_stable  : assert property (wvalid && !wready |=> $stable(wdata) && $stable(wstrb))
    else `uvm_error("SVA", $sformatf("AXI: WDATA/WSTRB changed while stalled"))
  ap_ar_stable : assert property (arvalid && !arready |=> $stable(araddr))
    else `uvm_error("SVA", $sformatf("AXI: ARADDR changed while stalled"))
  ap_b_stable  : assert property (bvalid && !bready |=> $stable(bresp))
    else `uvm_error("SVA", $sformatf("AXI: BRESP changed while stalled"))
  ap_r_stable  : assert property (rvalid && !rready |=> $stable(rdata) && $stable(rresp))
    else `uvm_error("SVA", $sformatf("AXI: RDATA/RRESP changed while stalled"))

  // ---------------- Legal responses (no EXOKAY on AXI4-Lite) ----------------
  ap_bresp_legal : assert property (bvalid |-> (bresp == 2'b00 || bresp == 2'b10))
    else `uvm_error("SVA", $sformatf("AXI: illegal BRESP %b", bresp))
  ap_rresp_legal : assert property (rvalid |-> (rresp == 2'b00 || rresp == 2'b10))
    else `uvm_error("SVA", $sformatf("AXI: illegal RRESP %b", rresp))

  // ---------------- No X on control signals out of reset ---------------------
  ap_no_x_ctrl : assert property (!$isunknown({awvalid, wvalid, bready, arvalid, rready,
                                               awready, wready, bvalid, arready, rvalid}))
    else `uvm_error("SVA", $sformatf("AXI: X/Z on a VALID/READY signal"))

  // ---------------- Valids are low during reset ------------------------------
  ap_reset_valids : assert property (disable iff (1'b0) !aresetn |-> !bvalid && !rvalid)
    else `uvm_error("SVA", $sformatf("AXI: slave VALID asserted during reset"))

  // ---------------- Coverage of interesting handshakes -----------------------
  cp_aw_stall   : cover property (awvalid && !awready);
  cp_b_backpres : cover property (bvalid && !bready ##1 bvalid && bready);
  cp_r_backpres : cover property (rvalid && !rready ##1 rvalid && rready);
  cp_w_before_aw: cover property (wvalid && wready && !awvalid);
  cp_slverr_b   : cover property (bvalid && bready && bresp == 2'b10);
  cp_slverr_r   : cover property (rvalid && rready && rresp == 2'b10);

endmodule
