// =============================================================================
// axil_monitor.sv - Passive AXI4-Lite monitor
// -----------------------------------------------------------------------------
// Samples every channel each clock through mon_cb and publishes one completed
// transaction per B or R handshake. Each transaction carries resp_cycle, the
// cycle in which BVALID/RVALID was first seen. The DUT commits a write (or
// samples a read) on the edge just before that, which is what the
// scoreboard's cycle-accurate model needs.
// =============================================================================

class axil_monitor extends uvm_monitor;
  `uvm_component_utils(axil_monitor)

  virtual axil_if vif;
  uvm_analysis_port #(axil_seq_item) ap;

  longint unsigned cycle;

  typedef struct { bit [AXIL_AW-1:0] addr; longint unsigned cyc; } aw_beat_t;
  typedef struct { bit [31:0] data; bit [3:0] strb; longint unsigned cyc; } w_beat_t;

  aw_beat_t        aw_q[$];
  w_beat_t         w_q[$];
  bit [AXIL_AW-1:0] ar_q[$];
  bit              b_seen, r_seen;
  longint unsigned b_first, r_first;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    ap = new("ap", this);
    if (!uvm_config_db#(virtual axil_if)::get(this, "", "vif", vif))
      `uvm_fatal("NOVIF", "virtual interface 'vif' not set for monitor")
  endfunction

  task run_phase(uvm_phase phase);
    forever begin
      @(vif.mon_cb);
      cycle++;
      if (vif.aresetn !== 1'b1) begin
        aw_q.delete(); w_q.delete(); ar_q.delete();
        b_seen = 0;    r_seen = 0;
        continue;
      end
      sample_write();
      sample_read();
    end
  endtask

  function void sample_write();
    aw_beat_t aw;
    w_beat_t  w;
    axil_seq_item t;
    if (vif.mon_cb.awvalid && vif.mon_cb.awready) begin
      aw.addr = vif.mon_cb.awaddr; aw.cyc = cycle;
      aw_q.push_back(aw);
    end
    if (vif.mon_cb.wvalid && vif.mon_cb.wready) begin
      w.data = vif.mon_cb.wdata; w.strb = vif.mon_cb.wstrb; w.cyc = cycle;
      w_q.push_back(w);
    end
    if (vif.mon_cb.bvalid && !b_seen) begin
      b_seen  = 1;
      b_first = cycle;
    end
    if (vif.mon_cb.bvalid && vif.mon_cb.bready) begin
      if (aw_q.size() == 0 || w_q.size() == 0) begin
        `uvm_error("MON", "B handshake without a matching AW and W beat")
      end else begin
        aw = aw_q.pop_front();
        w  = w_q.pop_front();
        t  = axil_seq_item::type_id::create("mon_wr");
        t.write      = 1;
        t.addr       = aw.addr;
        t.data       = w.data;
        t.strb       = w.strb;
        t.resp       = vif.mon_cb.bresp;
        t.resp_cycle = b_first;
        t.aw_w_order = (aw.cyc < w.cyc) ? 1 : (aw.cyc == w.cyc) ? 0 : -1;
        `uvm_info("MON", t.convert2string(), UVM_HIGH)
        ap.write(t);
      end
      b_seen = 0;
    end
  endfunction

  function void sample_read();
    axil_seq_item t;
    if (vif.mon_cb.arvalid && vif.mon_cb.arready)
      ar_q.push_back(vif.mon_cb.araddr);
    if (vif.mon_cb.rvalid && !r_seen) begin
      r_seen  = 1;
      r_first = cycle;
    end
    if (vif.mon_cb.rvalid && vif.mon_cb.rready) begin
      if (ar_q.size() == 0) begin
        `uvm_error("MON", "R handshake without a matching AR beat")
      end else begin
        t = axil_seq_item::type_id::create("mon_rd");
        t.write      = 0;
        t.addr       = ar_q.pop_front();
        t.data       = vif.mon_cb.rdata;
        t.strb       = '0;
        t.resp       = vif.mon_cb.rresp;
        t.resp_cycle = r_first;
        `uvm_info("MON", t.convert2string(), UVM_HIGH)
        ap.write(t);
      end
      r_seen = 0;
    end
  endfunction

endclass
