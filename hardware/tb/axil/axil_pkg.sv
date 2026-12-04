// =============================================================================
// axil_pkg.sv - Reusable AXI4-Lite UVM agent (from the axil-alu-uvm project)
// =============================================================================
`timescale 1ns/1ps

package axil_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  parameter int AXIL_AW = 8;

  `include "axil_seq_item.sv"
  `include "axil_driver.sv"
  `include "axil_monitor.sv"
  `include "axil_agent.sv"
endpackage
