// =============================================================================
// ivu_if.sv - Trusted tag port, alarms and verdict stream of the IVU
// =============================================================================
`timescale 1ns/1ps

interface ivu_if (input logic clk, input logic rst_n);
  logic        tag_we;
  logic [7:0]  tag_addr;
  logic [63:0] tag_wdata;
  logic        integrity_fail;
  logic        halt_trading;
  logic        verdict_valid;
  logic        verdict_bad;
  logic [15:0] verdict_idx;

  clocking drv_cb @(posedge clk);
    default input #1step output #1;
    output tag_we, tag_addr, tag_wdata;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input integrity_fail, halt_trading, verdict_valid, verdict_bad, verdict_idx;
  endclocking
endinterface
