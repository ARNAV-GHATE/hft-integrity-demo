// =============================================================================
// axil_driver.sv - AXI4-Lite master driver
// -----------------------------------------------------------------------------
// AW and W are driven from parallel threads with independent random delays, so
// the DUT sees AW-first, W-first and simultaneous orderings. B/R back-pressure
// is randomized through bready_delay / rready_delay. The response is written
// back into the request item (RAL adapter uses provides_responses = 0).
// =============================================================================

class axil_driver extends uvm_driver #(axil_seq_item);
  `uvm_component_utils(axil_driver)

  virtual axil_if vif;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual axil_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "virtual interface 'vif' not set for driver")
  endfunction

  task run_phase(uvm_phase phase);
    idle_bus();
    wait (vif.aresetn === 1'b1);
    @(vif.drv_cb);
    forever begin
      seq_item_port.get_next_item(req);
      `uvm_info("DRV", {"start ", req.convert2string()}, UVM_HIGH)
      if (req.write) drive_write(req);
      else           drive_read(req);
      `uvm_info("DRV", {"done  ", req.convert2string()}, UVM_HIGH)
      seq_item_port.item_done();
    end
  endtask

  // Asynchronous idle at time 0 (before the first clock).
  task idle_bus();
    vif.awvalid = 1'b0;  vif.awaddr = '0;
    vif.wvalid  = 1'b0;  vif.wdata  = '0;  vif.wstrb = '0;
    vif.bready  = 1'b0;
    vif.arvalid = 1'b0;  vif.araddr = '0;
    vif.rready  = 1'b0;
  endtask

  task drive_write(axil_seq_item t);
    fork
      begin : aw_thread
        repeat (t.aw_delay) @(vif.drv_cb);
        vif.drv_cb.awaddr  <= t.addr;
        vif.drv_cb.awvalid <= 1'b1;
        do @(vif.drv_cb); while (vif.drv_cb.awready !== 1'b1);
        vif.drv_cb.awvalid <= 1'b0;
      end
      begin : w_thread
        repeat (t.w_delay) @(vif.drv_cb);
        vif.drv_cb.wdata  <= t.data;
        vif.drv_cb.wstrb  <= t.strb;
        vif.drv_cb.wvalid <= 1'b1;
        do @(vif.drv_cb); while (vif.drv_cb.wready !== 1'b1);
        vif.drv_cb.wvalid <= 1'b0;
      end
    join
    repeat (t.bready_delay) @(vif.drv_cb);
    vif.drv_cb.bready <= 1'b1;
    do @(vif.drv_cb); while (vif.drv_cb.bvalid !== 1'b1);
    t.resp = vif.drv_cb.bresp;
    vif.drv_cb.bready <= 1'b0;
  endtask

  task drive_read(axil_seq_item t);
    repeat (t.ar_delay) @(vif.drv_cb);
    vif.drv_cb.araddr  <= t.addr;
    vif.drv_cb.arvalid <= 1'b1;
    do @(vif.drv_cb); while (vif.drv_cb.arready !== 1'b1);
    vif.drv_cb.arvalid <= 1'b0;
    repeat (t.rready_delay) @(vif.drv_cb);
    vif.drv_cb.rready <= 1'b1;
    do @(vif.drv_cb); while (vif.drv_cb.rvalid !== 1'b1);
    t.data = vif.drv_cb.rdata;
    t.resp = vif.drv_cb.rresp;
    vif.drv_cb.rready <= 1'b0;
  endtask

endclass
