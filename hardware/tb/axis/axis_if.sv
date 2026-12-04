// =============================================================================
// axis_if.sv - 64-bit AXI4-Stream interface (TDATA, TVALID, TREADY, TLAST)
// =============================================================================
`timescale 1ns/1ps

interface axis_if (input logic clk, input logic rst_n);
  logic [63:0] tdata;
  logic        tvalid;
  logic        tready;
  logic        tlast;

  // master side (drives tdata/tvalid/tlast)
  clocking mst_cb @(posedge clk);
    default input #1step output #1;
    output tdata, tvalid, tlast;
    input  tready;
  endclocking

  // slave side (drives tready)
  clocking slv_cb @(posedge clk);
    default input #1step output #1;
    output tready;
    input  tdata, tvalid, tlast;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input tdata, tvalid, tready, tlast;
  endclocking
endinterface
