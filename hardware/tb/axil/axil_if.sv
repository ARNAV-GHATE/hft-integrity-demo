// =============================================================================
// axil_if.sv - AXI4-Lite interface with driver/monitor clocking blocks
// =============================================================================
`timescale 1ns/1ps

interface axil_if #(parameter int AW = 8) (input logic aclk, input logic aresetn);

  logic [AW-1:0] awaddr;
  logic          awvalid;
  logic          awready;
  logic [31:0]   wdata;
  logic [3:0]    wstrb;
  logic          wvalid;
  logic          wready;
  logic [1:0]    bresp;
  logic          bvalid;
  logic          bready;
  logic [AW-1:0] araddr;
  logic          arvalid;
  logic          arready;
  logic [31:0]   rdata;
  logic [1:0]    rresp;
  logic          rvalid;
  logic          rready;
  logic          irq;

  // Driver: drive 1ns after the edge, sample just before it.
  clocking drv_cb @(posedge aclk);
    default input #1step output #1;
    output awaddr, awvalid, wdata, wstrb, wvalid, bready, araddr, arvalid, rready;
    input  awready, wready, bresp, bvalid, arready, rdata, rresp, rvalid, irq;
  endclocking

  // Monitor: sample everything just before the edge.
  clocking mon_cb @(posedge aclk);
    default input #1step;
    input awaddr, awvalid, awready, wdata, wstrb, wvalid, wready, bresp, bvalid, bready,
          araddr, arvalid, arready, rdata, rresp, rvalid, rready, irq;
  endclocking

endinterface
