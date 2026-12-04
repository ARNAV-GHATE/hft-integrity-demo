// =============================================================================
// axis_pkg.sv - AXI4-Stream UVM agent (block-level transactions)
// -----------------------------------------------------------------------------
//  axis_block       : one weight block (TLAST on the last word)
//  axis_cfg         : runtime knobs - input idle gaps, output back-pressure
//  axis_mst_driver  : drives blocks with random idle cycles between words
//  axis_slv_driver  : drives TREADY with a configurable ready probability
//  axis_monitor     : rebuilds blocks, cycle-timestamps first/last word, counts stalls
// =============================================================================
`timescale 1ns/1ps

package axis_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  class axis_block extends uvm_sequence_item;
    `uvm_object_utils(axis_block)
    bit [63:0]       data[];
    // monitor-filled
    longint unsigned t_first, t_last;     // handshake cycles of first and last word
    int unsigned     stalls;              // cycles with TVALID=1, TREADY=0

    function new(string name = "axis_block"); super.new(name); endfunction

    virtual function string convert2string();
      return $sformatf("block %0d words [0]=%016h  cyc %0d..%0d  stalls %0d",
                       data.size(), data.size() ? data[0] : 64'h0, t_first, t_last, stalls);
    endfunction
  endclass

  class axis_cfg extends uvm_object;
    `uvm_object_utils(axis_cfg)
    int unsigned gap_pct   = 0;     // master: % chance of idle cycles before a word
    int unsigned max_gap   = 3;
    int unsigned ready_pct = 100;   // slave: % of cycles with TREADY = 1
    function new(string name = "axis_cfg"); super.new(name); endfunction
  endclass

  typedef uvm_sequencer #(axis_block) axis_sequencer;

  // ---------------------------------------------------------------------------
  class axis_mst_driver extends uvm_driver #(axis_block);
    `uvm_component_utils(axis_mst_driver)
    virtual axis_if vif;
    axis_cfg        cfg;
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    task run_phase(uvm_phase phase);
      vif.tvalid = 0; vif.tdata = 0; vif.tlast = 0;
      wait (vif.rst_n === 1'b1);
      @(vif.mst_cb);
      forever begin
        seq_item_port.get_next_item(req);
        foreach (req.data[i]) begin
          if (cfg.gap_pct && $urandom_range(0, 99) < cfg.gap_pct)
            repeat ($urandom_range(1, cfg.max_gap)) @(vif.mst_cb);
          vif.mst_cb.tdata  <= req.data[i];
          vif.mst_cb.tlast  <= (i == req.data.size() - 1);
          vif.mst_cb.tvalid <= 1'b1;
          do @(vif.mst_cb); while (vif.mst_cb.tready !== 1'b1);
          vif.mst_cb.tvalid <= 1'b0;
          vif.mst_cb.tlast  <= 1'b0;
        end
        seq_item_port.item_done();
      end
    endtask
  endclass

  // ---------------------------------------------------------------------------
  class axis_slv_driver extends uvm_component;
    `uvm_component_utils(axis_slv_driver)
    virtual axis_if vif;
    axis_cfg        cfg;
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    task run_phase(uvm_phase phase);
      vif.tready = 0;
      wait (vif.rst_n === 1'b1);
      forever begin
        @(vif.slv_cb);
        vif.slv_cb.tready <= ($urandom_range(0, 99) < cfg.ready_pct);
      end
    endtask
  endclass

  // ---------------------------------------------------------------------------
  class axis_monitor extends uvm_monitor;
    `uvm_component_utils(axis_monitor)
    virtual axis_if vif;
    uvm_analysis_port #(axis_block) ap;
    longint unsigned cycle;
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase); ap = new("ap", this); endfunction

    task run_phase(uvm_phase phase);
      bit [63:0]       words[$];
      longint unsigned t0;
      int unsigned     stalls;
      axis_block       b;
      forever begin
        @(vif.mon_cb);
        cycle++;
        if (vif.rst_n !== 1'b1) begin words.delete(); stalls = 0; continue; end
        if (vif.mon_cb.tvalid && !vif.mon_cb.tready) stalls++;
        if (vif.mon_cb.tvalid && vif.mon_cb.tready) begin
          if (words.size() == 0) t0 = cycle;
          words.push_back(vif.mon_cb.tdata);
          if (vif.mon_cb.tlast) begin
            b = axis_block::type_id::create("mon_blk");
            b.data = new[words.size()];
            foreach (words[i]) b.data[i] = words[i];
            b.t_first = t0; b.t_last = cycle; b.stalls = stalls;
            ap.write(b);
            words.delete(); stalls = 0;
          end
        end
      end
    endtask
  endclass

  // ---------------------------------------------------------------------------
  class axis_agent extends uvm_agent;
    `uvm_component_utils(axis_agent)
    bit             is_master = 1;     // 1: drives data; 0: drives TREADY
    axis_cfg        cfg;
    axis_sequencer  sqr;
    axis_mst_driver mdrv;
    axis_slv_driver sdrv;
    axis_monitor    mon;
    virtual axis_if vif;
    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual axis_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", {"axis vif not set for ", get_full_name()})
      if (cfg == null) cfg = axis_cfg::type_id::create("cfg");
      mon = axis_monitor::type_id::create("mon", this);
      if (is_master) begin
        sqr  = axis_sequencer::type_id::create("sqr", this);
        mdrv = axis_mst_driver::type_id::create("drv", this);
      end else begin
        sdrv = axis_slv_driver::type_id::create("drv", this);
      end
    endfunction

    function void connect_phase(uvm_phase phase);
      mon.vif = vif;
      if (is_master) begin
        mdrv.vif = vif; mdrv.cfg = cfg;
        mdrv.seq_item_port.connect(sqr.seq_item_export);
      end else begin
        sdrv.vif = vif; sdrv.cfg = cfg;
      end
    endfunction
  endclass

endpackage
