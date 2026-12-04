// =============================================================================
// ivu_tests.sv - Tests
// =============================================================================

class ivu_base_test extends uvm_test;
  `uvm_component_utils(ivu_base_test)
  ivu_env env;
  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  function void build_phase(uvm_phase phase);
    env = ivu_env::type_id::create("env", this);
  endfunction

  virtual function ivu_base_vseq make_vseq();
    return null;
  endfunction

  task run_phase(uvm_phase phase);
    ivu_base_vseq v;
    phase.raise_objection(this);
    if (ivu_ref_selftest() != 1) `uvm_fatal("REF", "DPI-C reference model self-test failed")
    wait (env.vif.rst_n === 1'b1);
    env.wait_cycles(5);
    v = make_vseq();
    v.env = env;
    v.start(null);
    env.wait_cycles(20);
    phase.drop_objection(this);
  endtask

  function void report_phase(uvm_phase phase);
    uvm_report_server svr = uvm_report_server::get_server();
    int n = svr.get_severity_count(UVM_ERROR) + svr.get_severity_count(UVM_FATAL);
    if (n == 0) `uvm_info("RESULT", "\n\n    ****  TEST PASSED  ****\n", UVM_NONE)
    else        `uvm_info("RESULT", $sformatf("\n\n    ****  TEST FAILED (%0d errors)  ****\n", n), UVM_NONE)
  endfunction
endclass

`define IVU_TEST(NAME, VSEQ, EXTRA) \
class NAME extends ivu_base_test; \
  `uvm_component_utils(NAME) \
  function new(string name, uvm_component parent); super.new(name, parent); endfunction \
  virtual function ivu_base_vseq make_vseq(); \
    VSEQ v = VSEQ::type_id::create("v"); \
    EXTRA \
    return v; \
  endfunction \
endclass

`IVU_TEST(ivu_smoke_test,     ivu_smoke_vseq,     )
`IVU_TEST(ivu_rand_test,      ivu_rand_vseq,      begin int n; if ($value$plusargs("ROUNDS=%d", n)) v.rounds = n; end)
`IVU_TEST(ivu_replay_test,    ivu_replay_vseq,    )
`IVU_TEST(ivu_crc_evade_test, ivu_crc_evade_vseq, )
`IVU_TEST(ivu_key_test,       ivu_key_vseq,       )
`IVU_TEST(ivu_drop_halt_test, ivu_drop_halt_vseq, )
`IVU_TEST(ivu_latency_test,   ivu_latency_vseq,   )

// Every scenario in one run (best single-run coverage).
class ivu_full_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_full_vseq)
  function new(string name = "ivu_full_vseq"); super.new(name); endfunction
  task body();
    ivu_base_vseq s[$];
    ivu_rand_vseq r;
    s.push_back(ivu_smoke_vseq::type_id::create("smoke"));
    s.push_back(ivu_crc_evade_vseq::type_id::create("evade"));
    s.push_back(ivu_drop_halt_vseq::type_id::create("drop"));
    s.push_back(ivu_replay_vseq::type_id::create("replay"));
    r = ivu_rand_vseq::type_id::create("rand"); r.rounds = 20; s.push_back(r);
    s.push_back(ivu_key_vseq::type_id::create("key"));        // last: LOCK lasts until reset
    foreach (s[i]) begin s[i].env = env; s[i].start(null, this); end
  endtask
endclass

`IVU_TEST(ivu_full_test, ivu_full_vseq, )
