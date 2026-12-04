// =============================================================================
// axil_agent.sv - Agent config, agent, and RAL adapter
// =============================================================================

typedef uvm_sequencer #(axil_seq_item) axil_sequencer;

class axil_agent_cfg extends uvm_object;
  `uvm_object_utils(axil_agent_cfg)
  uvm_active_passive_enum is_active = UVM_ACTIVE;
  function new(string name = "axil_agent_cfg");
    super.new(name);
  endfunction
endclass

class axil_agent extends uvm_agent;
  `uvm_component_utils(axil_agent)

  axil_agent_cfg cfg;
  axil_sequencer sqr;
  axil_driver    drv;
  axil_monitor   mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(axil_agent_cfg)::get(this, "", "cfg", cfg))
      cfg = axil_agent_cfg::type_id::create("cfg");
    mon = axil_monitor::type_id::create("mon", this);
    if (cfg.is_active == UVM_ACTIVE) begin
      sqr = axil_sequencer::type_id::create("sqr", this);
      drv = axil_driver::type_id::create("drv", this);
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    if (cfg.is_active == UVM_ACTIVE)
      drv.seq_item_port.connect(sqr.seq_item_export);
  endfunction
endclass

// -----------------------------------------------------------------------------
// RAL adapter: uvm_reg_bus_op <-> axil_seq_item
// -----------------------------------------------------------------------------
class axil_reg_adapter extends uvm_reg_adapter;
  `uvm_object_utils(axil_reg_adapter)

  function new(string name = "axil_reg_adapter");
    super.new(name);
    supports_byte_enable = 0;   // RAL front-door always writes full words
    provides_responses   = 0;   // driver fills response into the request item
  endfunction

  virtual function uvm_sequence_item reg2bus(const ref uvm_reg_bus_op rw);
    axil_seq_item t = axil_seq_item::type_id::create("reg_item");
    if (!t.randomize()) `uvm_error("ADAPTER", "timing randomization failed")
    t.write = (rw.kind == UVM_WRITE);
    t.addr  = rw.addr[AXIL_AW-1:0];
    t.data  = rw.data[31:0];
    t.strb  = 4'hF;
    return t;
  endfunction

  virtual function void bus2reg(uvm_sequence_item bus_item, ref uvm_reg_bus_op rw);
    axil_seq_item t;
    if (!$cast(t, bus_item)) begin
      `uvm_fatal("ADAPTER", "bus2reg: wrong item type")
      return;
    end
    rw.kind    = t.write ? UVM_WRITE : UVM_READ;
    rw.addr    = t.addr;
    rw.data    = t.data;
    rw.byte_en = t.write ? t.strb : 4'hF;
    rw.n_bits  = 32;
    rw.status  = (t.resp == 2'b00) ? UVM_IS_OK : UVM_NOT_OK;
  endfunction
endclass
