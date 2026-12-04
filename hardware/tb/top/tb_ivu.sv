// =============================================================================
// tb_ivu.sv - IVU testbench top
// =============================================================================
`timescale 1ns/1ps

module tb_ivu;
  import uvm_pkg::*;
  `include "uvm_macros.svh"
  import ivu_test_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #2 clk = ~clk;                       // 250 MHz
  initial begin
    repeat (5) @(posedge clk);
    rst_n <= 1'b1;
  end

  axil_if #(.AW(8)) cfg (.aclk(clk), .aresetn(rst_n));
  axis_if           win (.clk, .rst_n);
  axis_if           wout(.clk, .rst_n);
  ivu_if            ivu (.clk, .rst_n);

  ivu_top dut (
    .clk, .rst_n,
    .s_axis_tdata (win.tdata),  .s_axis_tvalid(win.tvalid),  .s_axis_tready(win.tready),  .s_axis_tlast(win.tlast),
    .m_axis_tdata (wout.tdata), .m_axis_tvalid(wout.tvalid), .m_axis_tready(wout.tready), .m_axis_tlast(wout.tlast),
    .awaddr (cfg.awaddr), .awvalid(cfg.awvalid), .awready(cfg.awready),
    .wdata  (cfg.wdata),  .wstrb  (cfg.wstrb),   .wvalid (cfg.wvalid),  .wready (cfg.wready),
    .bresp  (cfg.bresp),  .bvalid (cfg.bvalid),  .bready (cfg.bready),
    .araddr (cfg.araddr), .arvalid(cfg.arvalid), .arready(cfg.arready),
    .rdata  (cfg.rdata),  .rresp  (cfg.rresp),   .rvalid (cfg.rvalid),  .rready (cfg.rready),
    .tag_we (ivu.tag_we), .tag_addr(ivu.tag_addr), .tag_wdata(ivu.tag_wdata),
    .integrity_fail(ivu.integrity_fail), .halt_trading(ivu.halt_trading),
    .verdict_valid(ivu.verdict_valid), .verdict_bad(ivu.verdict_bad), .verdict_idx(ivu.verdict_idx)
  );
  assign cfg.irq = ivu.integrity_fail;

  axil_protocol_sva #(.AW(8)) u_axil_sva (
    .aclk(clk), .aresetn(rst_n),
    .awaddr(cfg.awaddr), .awvalid(cfg.awvalid), .awready(cfg.awready),
    .wdata(cfg.wdata), .wstrb(cfg.wstrb), .wvalid(cfg.wvalid), .wready(cfg.wready),
    .bresp(cfg.bresp), .bvalid(cfg.bvalid), .bready(cfg.bready),
    .araddr(cfg.araddr), .arvalid(cfg.arvalid), .arready(cfg.arready),
    .rdata(cfg.rdata), .rresp(cfg.rresp), .rvalid(cfg.rvalid), .rready(cfg.rready)
  );

  initial begin
    ivu.tag_we = 0; ivu.tag_addr = 0; ivu.tag_wdata = 0;
    uvm_config_db#(virtual axil_if)::set(null, "uvm_test_top.env.axil*", "vif", cfg);
    uvm_config_db#(virtual axis_if)::set(null, "uvm_test_top.env.axis_in*", "vif", win);
    uvm_config_db#(virtual axis_if)::set(null, "uvm_test_top.env.axis_out*", "vif", wout);
    uvm_config_db#(virtual ivu_if)::set(null, "uvm_test_top.env", "ivu_vif", ivu);
    run_test();
  end

  initial if ($test$plusargs("WAVES")) begin
    $dumpfile("ivu.vcd");
    $dumpvars(0, tb_ivu);
  end
endmodule
