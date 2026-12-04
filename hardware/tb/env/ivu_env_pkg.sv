// =============================================================================
// ivu_env_pkg.sv - IVU verification environment
// -----------------------------------------------------------------------------
//  ivu_ref          : DPI-C reference model (CRC-32, SipHash-2-4, CRC forger)
//  ivu_verdict_mon  : publishes the DUT's per-block verdicts and alarm pulses
//  ivu_scoreboard   : predicts every verdict and every output block, checks
//                     register reads (keys must read 0, counters must match)
//  ivu_coverage     : mode x forwarding x block size x verdict x scenario
//  ivu_latency      : verdict latency, store-and-forward delay, block period
//  ivu_env          : agents + the trusted tag loader
// =============================================================================
`timescale 1ns/1ps

package ivu_env_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"
  import axil_pkg::*;
  import axis_pkg::*;

  // ---------------------------------------------------------------- DPI-C
  import "DPI-C" function int              ivu_ref_selftest();
  import "DPI-C" function void             ivu_crc_init();
  import "DPI-C" function void             ivu_crc_update64(input longint unsigned w);
  import "DPI-C" function int unsigned     ivu_crc_final();
  import "DPI-C" function void             ivu_sip_init(input longint unsigned k0, input longint unsigned k1);
  import "DPI-C" function void             ivu_sip_update64(input longint unsigned m);
  import "DPI-C" function longint unsigned ivu_sip_final();
  import "DPI-C" function void             ivu_forge_reset(input int nwords);
  import "DPI-C" function void             ivu_forge_set_word(input int i, input longint unsigned w);
  import "DPI-C" function longint unsigned ivu_forge_get_word(input int i);
  import "DPI-C" function void             ivu_forge_flip(input int byte_i, input int bit_i);
  import "DPI-C" function int              ivu_forge_solve(input int allowed_mask);
  import "DPI-C" function longint unsigned ivu_crc_append_word(input int unsigned crc_now,
                                                               input int unsigned crc_want);

  // ---------------------------------------------------------------- constants
  parameter int          TAG_DEPTH = 256;
  parameter logic [31:0] IVU_ID    = 32'h1F00_0001;
  localparam bit [7:0] A_CTRL = 8'h00, A_BLKSZ = 8'h04, A_STATUS = 8'h08, A_OK = 8'h0C,
                       A_BAD = 8'h10, A_LASTBAD = 8'h14, A_ID = 8'h18, A_BLKIDX = 8'h1C,
                       A_KEY0 = 8'h20;

  // Scenario label set by the running sequence (sampled by coverage).
  typedef enum int { SC_CLEAN, SC_RANDOM_FLIP, SC_REPLAY, SC_CRC_EVADE, SC_LEN_ERR, SC_KEY } scenario_e;
  scenario_e g_scenario = SC_CLEAN;

  // ---------------------------------------------------------------- reference model
  class ivu_ref;
    static function bit [31:0] crc(const ref bit [63:0] w[]);
      ivu_crc_init();
      foreach (w[i]) ivu_crc_update64(w[i]);
      return ivu_crc_final();
    endfunction
    static function bit [63:0] sip(const ref bit [63:0] w[], input bit [127:0] key);
      ivu_sip_init(key[63:0], key[127:64]);
      foreach (w[i]) ivu_sip_update64(w[i]);
      return ivu_sip_final();
    endfunction
    static function bit [63:0] tag(const ref bit [63:0] w[], input bit mode, input bit [127:0] key);
      return mode ? sip(w, key) : {32'h0, crc(w)};
    endfunction
  endclass

  // ---------------------------------------------------------------- verdict monitor
  class ivu_verdict extends uvm_object;
    `uvm_object_utils(ivu_verdict)
    int unsigned     idx;
    bit              bad;
    longint unsigned cycle;
    function new(string name = "ivu_verdict"); super.new(name); endfunction
  endclass

  class ivu_verdict_mon extends uvm_monitor;
    `uvm_component_utils(ivu_verdict_mon)
    virtual ivu_if vif;
    uvm_analysis_port #(ivu_verdict) ap;
    longint unsigned cycle;
    int unsigned     n_fail_pulses;
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase); ap = new("ap", this); endfunction
    task run_phase(uvm_phase phase);
      ivu_verdict v;
      forever begin
        @(vif.mon_cb);
        cycle++;
        if (vif.rst_n !== 1'b1) continue;
        if (vif.mon_cb.integrity_fail) n_fail_pulses++;
        if (vif.mon_cb.verdict_valid) begin
          v = ivu_verdict::type_id::create("v");
          v.idx = vif.mon_cb.verdict_idx; v.bad = vif.mon_cb.verdict_bad; v.cycle = cycle;
          ap.write(v);
        end
      end
    endtask
  endclass

  // ---------------------------------------------------------------- scoreboard
  `uvm_analysis_imp_decl(_in)
  `uvm_analysis_imp_decl(_out)
  `uvm_analysis_imp_decl(_vd)
  `uvm_analysis_imp_decl(_cfg)

  class ivu_exp extends uvm_object;
    `uvm_object_utils(ivu_exp)
    int unsigned idx;
    bit          bad, len_err;
    bit          mode, fwd, drop;
    int unsigned words;
    function new(string name = "ivu_exp"); super.new(name); endfunction
  endclass

  class ivu_scoreboard extends uvm_scoreboard;
    `uvm_component_utils(ivu_scoreboard)
    uvm_analysis_imp_in  #(axis_block,    ivu_scoreboard) in_imp;
    uvm_analysis_imp_out #(axis_block,    ivu_scoreboard) out_imp;
    uvm_analysis_imp_vd  #(ivu_verdict,   ivu_scoreboard) vd_imp;
    uvm_analysis_imp_cfg #(axil_seq_item, ivu_scoreboard) cfg_imp;
    uvm_analysis_port    #(ivu_exp)                       exp_ap;   // -> coverage

    // shadow of the DUT configuration (from observed AXI4-Lite writes)
    bit          en, mode, fwd, drop, halt_en, key_locked;
    int unsigned blk_words = 8;
    bit [127:0]  key;
    bit [63:0]   ref_tags[int unsigned];
    int unsigned blk_idx;

    ivu_exp      exp_v[$];
    axis_block   exp_out[$];
    int unsigned dut_ok, dut_bad, n_checks, n_err;

    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase);
      in_imp = new("in_imp", this); out_imp = new("out_imp", this);
      vd_imp = new("vd_imp", this); cfg_imp = new("cfg_imp", this);
      exp_ap = new("exp_ap", this);
    endfunction

    function void set_ref_tag(int unsigned idx, bit [63:0] t); ref_tags[idx] = t; endfunction

    function void chk(bit ok, string msg);
      n_checks++;
      if (!ok) begin n_err++; `uvm_error("SCB", msg) end
    endfunction

    // ---- configuration writes and register reads
    function void write_cfg(axil_seq_item t);
      if (t.write) begin
        if (t.resp != 0) return;
        case (t.addr)
          A_CTRL: if (t.strb[0]) begin
            en = t.data[0]; mode = t.data[1]; fwd = t.data[2];
            halt_en = t.data[4]; drop = t.data[5];
            if (t.data[3]) key_locked = 1;
          end
          A_BLKSZ: begin
            if (t.strb[0]) blk_words[7:0]  = t.data[7:0];
            if (t.strb[1]) blk_words[15:8] = t.data[15:8];
          end
          default: ;
        endcase
        if (t.addr == A_CTRL && t.strb[1] && t.data[8]) begin
          blk_idx = 0; dut_ok = 0; dut_bad = 0;
        end
        if (t.addr >= A_KEY0 && t.addr <= A_KEY0 + 12 && t.addr[1:0] == 0 && !key_locked)
          for (int b = 0; b < 4; b++)
            if (t.strb[b]) key[32 * ((t.addr - A_KEY0) >> 2) + 8 * b +: 8] = t.data[8 * b +: 8];
      end else begin
        if (t.addr >= A_KEY0 && t.addr <= A_KEY0 + 12)
          chk(t.data == 0, $sformatf("KEY register 0x%02h leaked 0x%08h on a read", t.addr, t.data));
        case (t.addr)
          A_OK:  chk(t.data == dut_ok,  $sformatf("OK_CNT read %0d, verdicts seen %0d", t.data, dut_ok));
          A_BAD: chk(t.data == dut_bad, $sformatf("BAD_CNT read %0d, verdicts seen %0d", t.data, dut_bad));
          A_ID:  chk(t.data == IVU_ID,  $sformatf("ID read 0x%08h", t.data));
          default: ;
        endcase
      end
    endfunction

    // ---- input block: predict its verdict and whether it is forwarded
    function void write_in(axis_block b);
      ivu_exp e = ivu_exp::type_id::create("e");
      bit [63:0] t;
      e.idx = blk_idx++; e.mode = mode; e.fwd = fwd; e.drop = drop; e.words = b.data.size();
      e.len_err = (b.data.size() != blk_words);
      t = ivu_ref::tag(b.data, mode, key);
      if (!ref_tags.exists(e.idx) || e.idx >= TAG_DEPTH) e.bad = 1;
      else e.bad = e.len_err || (mode ? (t != ref_tags[e.idx]) : (t[31:0] != ref_tags[e.idx][31:0]));
      exp_v.push_back(e);
      exp_ap.write(e);
      if (!(fwd && drop && e.bad)) exp_out.push_back(b);
    endfunction

    // ---- DUT verdict
    function void write_vd(ivu_verdict v);
      ivu_exp e;
      if (exp_v.size() == 0) begin chk(0, $sformatf("unexpected verdict for block %0d", v.idx)); return; end
      e = exp_v.pop_front();
      if (v.bad) dut_bad++; else dut_ok++;
      chk(v.idx == e.idx, $sformatf("verdict index %0d, expected %0d", v.idx, e.idx));
      chk(v.bad == e.bad, $sformatf("block %0d verdict %s, expected %s (mode %s, len_err %0d)", e.idx,
          v.bad ? "BAD" : "ok", e.bad ? "BAD" : "ok", e.mode ? "SipHash" : "CRC-32", e.len_err));
    endfunction

    // ---- output block must equal the next expected forwarded block
    function void write_out(axis_block b);
      axis_block x;
      if (exp_out.size() == 0) begin
        chk(0, "output block with nothing expected (a dropped block leaked?)"); return;
      end
      x = exp_out.pop_front();
      chk(b.data.size() == x.data.size(),
          $sformatf("output block has %0d words, expected %0d", b.data.size(), x.data.size()));
      foreach (b.data[i])
        if (i < x.data.size() && b.data[i] != x.data[i]) begin
          chk(0, $sformatf("output word %0d = %016h, expected %016h", i, b.data[i], x.data[i]));
          break;
        end
      n_checks++;
    endfunction

    function void check_phase(uvm_phase phase);
      if (exp_v.size())   `uvm_error("SCB", $sformatf("%0d verdicts never arrived", exp_v.size()))
      if (exp_out.size()) `uvm_error("SCB", $sformatf("%0d forwarded blocks never left the IVU", exp_out.size()))
      if (n_checks == 0)  `uvm_error("SCB", "scoreboard made no checks")
    endfunction

    function void report_phase(uvm_phase phase);
      `uvm_info("SCB_SUMMARY", $sformatf("checks=%0d mismatches=%0d verdicts ok=%0d bad=%0d",
                n_checks, n_err, dut_ok, dut_bad), UVM_NONE)
    endfunction
  endclass

  // ---------------------------------------------------------------- coverage
  class ivu_coverage extends uvm_subscriber #(ivu_exp);
    `uvm_component_utils(ivu_coverage)
    ivu_exp    e;
    scenario_e sc;

    covergroup cg;
      option.per_instance = 1;
      cp_mode : coverpoint e.mode { bins crc = {0}; bins siphash = {1}; }
      cp_fwd  : coverpoint e.fwd  { bins cut_through = {0}; bins store_fwd = {1}; }
      cp_drop : coverpoint e.drop iff (e.fwd) { bins forward_bad = {0}; bins drop_bad = {1}; }
      cp_blk  : coverpoint e.words {
        bins b64 = {8}; bins b128_256 = {[16:32]}; bins b512_1k = {[64:128]}; bins b2k_4k = {[256:512]};
        bins odd = default;
      }
      cp_bad  : coverpoint e.bad  { bins pass = {0}; bins fail = {1}; }
      cp_len  : coverpoint e.len_err { bins ok = {0}; bins len_error = {1}; }
      cp_sc   : coverpoint sc {
        bins clean = {SC_CLEAN}; bins random_flip = {SC_RANDOM_FLIP}; bins replay = {SC_REPLAY};
        bins crc_evade = {SC_CRC_EVADE}; bins len_err = {SC_LEN_ERR}; bins key = {SC_KEY};
      }
      x_mode_fwd_bad : cross cp_mode, cp_fwd, cp_bad;
      x_mode_blk     : cross cp_mode, cp_blk;
      x_evade        : cross cp_sc, cp_mode, cp_bad {
        // Under the CRC-evading scenario, forged blocks fail SipHash and untouched blocks
        // pass both. CRC-32 flagging anything here would mean the forger is broken.
        ignore_bins  other      = !binsof(cp_sc) intersect {SC_CRC_EVADE};
        illegal_bins crc_caught = binsof(cp_sc) intersect {SC_CRC_EVADE} &&
                                  binsof(cp_mode.crc) && binsof(cp_bad.fail);
      }
    endgroup

    function new(string name, uvm_component parent); super.new(name, parent); cg = new(); endfunction
    function void write(ivu_exp t); e = t; sc = g_scenario; cg.sample(); endfunction
    function void report_phase(uvm_phase phase);
      `uvm_info("COVERAGE", $sformatf("ivu functional coverage = %0.2f%%", cg.get_inst_coverage()), UVM_NONE)
      `uvm_info("COVERAGE", $sformatf({"  mode %0.0f%%  fwd %0.0f%%  drop %0.0f%%  blk %0.0f%%  verdict %0.0f%%  ",
                "len %0.0f%%  scenario %0.0f%%  | mode x fwd x verdict %0.0f%%  mode x blk %0.0f%%  evade %0.0f%%"},
                cg.cp_mode.get_inst_coverage(), cg.cp_fwd.get_inst_coverage(), cg.cp_drop.get_inst_coverage(),
                cg.cp_blk.get_inst_coverage(), cg.cp_bad.get_inst_coverage(), cg.cp_len.get_inst_coverage(),
                cg.cp_sc.get_inst_coverage(), cg.x_mode_fwd_bad.get_inst_coverage(),
                cg.x_mode_blk.get_inst_coverage(), cg.x_evade.get_inst_coverage()), UVM_NONE)
    endfunction
  endclass

  // ---------------------------------------------------------------- latency collector
  class ivu_latency extends uvm_component;
    `uvm_component_utils(ivu_latency)
    uvm_analysis_imp_in  #(axis_block,  ivu_latency) in_imp;
    uvm_analysis_imp_out #(axis_block,  ivu_latency) out_imp;
    uvm_analysis_imp_vd  #(ivu_verdict, ivu_latency) vd_imp;
    ivu_scoreboard scb;                         // for the current configuration
    longint unsigned in_last[$], in_last_v[$], in_first_prev;
    bit              have_prev;
    typedef struct { bit mode; bit fwd; int words; string what; longint unsigned v; } sample_t;
    sample_t samples[$];
    bit              enabled;

    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase);
      in_imp = new("in_imp", this); out_imp = new("out_imp", this); vd_imp = new("vd_imp", this);
    endfunction

    function void add(string what, longint unsigned v);
      sample_t s;
      if (!enabled) return;
      s.mode = scb.mode; s.fwd = scb.fwd; s.words = scb.blk_words; s.what = what; s.v = v;
      samples.push_back(s);
    endfunction

    function void restart(); have_prev = 0; in_last.delete(); in_last_v.delete(); endfunction

    function void write_in(axis_block b);
      if (have_prev) add("period", b.t_first - in_first_prev);
      in_first_prev = b.t_first; have_prev = 1;
      in_last.push_back(b.t_last);
      in_last_v.push_back(b.t_last);
    endfunction
    function void write_vd(ivu_verdict v);
      if (in_last_v.size()) add("verdict", v.cycle - in_last_v.pop_front());
    endfunction
    function void write_out(axis_block b);
      longint unsigned l;
      if (in_last.size()) begin
        l = in_last.pop_front();
        if (scb.fwd) add("release", b.t_first - l);    // cut-through releases before TLAST
      end
    endfunction

    function longint unsigned median(string what, bit mode, bit fwd, int words);
      longint unsigned v[$];
      foreach (samples[i])
        if (samples[i].what == what && samples[i].mode == mode && samples[i].fwd == fwd &&
            samples[i].words == words) v.push_back(samples[i].v);
      if (v.size() == 0) return 0;
      v.sort();
      return v[v.size() / 2];
    endfunction

    function void report_phase(uvm_phase phase);
      string path;
      int    fd;
      int    sizes[$] = '{8, 32, 128, 512};
      if (samples.size() == 0) return;
      `uvm_info("LATENCY", "mode     words | period (cyc/block) | verdict after TLAST | S&F release after TLAST", UVM_NONE)
      foreach (sizes[i])
        for (int m = 0; m < 2; m++)
          `uvm_info("LATENCY", $sformatf("%-8s %5d | %18d | %19d | %d", m ? "SipHash" : "CRC-32", sizes[i],
                    median("period", m, 1, sizes[i]), median("verdict", m, 1, sizes[i]),
                    median("release", m, 1, sizes[i])), UVM_NONE)
      if ($value$plusargs("LAT_CSV=%s", path)) begin
        fd = $fopen(path, "w");
        $fdisplay(fd, "mode,block,cycles_per_block,verdict_cycles,release_cycles");
        foreach (sizes[i])
          for (int m = 0; m < 2; m++) begin
            string mname;
            if (m) mname = "siphash"; else mname = "crc32";   // (a ternary pads to equal width)
            $fdisplay(fd, "%s,%0d,%0d,%0d,%0d", mname, sizes[i] * 8,
                      median("period", m, 1, sizes[i]), median("verdict", m, 1, sizes[i]),
                      median("release", m, 1, sizes[i]));
          end
        $fclose(fd);
        `uvm_info("LATENCY", {"wrote ", path}, UVM_NONE)
      end
    endfunction
  endclass

  // ---------------------------------------------------------------- environment
  class ivu_env extends uvm_env;
    `uvm_component_utils(ivu_env)
    axil_agent      axil;
    axis_agent      axis_in, axis_out;
    ivu_verdict_mon vmon;
    ivu_scoreboard  scb;
    ivu_coverage    cov;
    ivu_latency     lat;
    virtual ivu_if  vif;

    function new(string name, uvm_component parent); super.new(name, parent); endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual ivu_if)::get(this, "", "ivu_vif", vif))
        `uvm_fatal("NOVIF", "ivu_vif not set")
      axil     = axil_agent::type_id::create("axil", this);
      axis_in  = axis_agent::type_id::create("axis_in", this);
      axis_out = axis_agent::type_id::create("axis_out", this);
      axis_in.is_master  = 1;
      axis_out.is_master = 0;
      vmon = ivu_verdict_mon::type_id::create("vmon", this);
      scb  = ivu_scoreboard::type_id::create("scb", this);
      cov  = ivu_coverage::type_id::create("cov", this);
      lat  = ivu_latency::type_id::create("lat", this);
    endfunction

    function void connect_phase(uvm_phase phase);
      vmon.vif = vif;
      lat.scb  = scb;
      axil.mon.ap.connect(scb.cfg_imp);
      axis_in.mon.ap.connect(scb.in_imp);
      axis_out.mon.ap.connect(scb.out_imp);
      vmon.ap.connect(scb.vd_imp);
      scb.exp_ap.connect(cov.analysis_export);
      axis_in.mon.ap.connect(lat.in_imp);
      axis_out.mon.ap.connect(lat.out_imp);
      vmon.ap.connect(lat.vd_imp);
    endfunction

    // Trusted tag loader: private port, not visible on AXI.
    task load_tag(int unsigned idx, bit [63:0] t);
      vif.drv_cb.tag_we    <= 1'b1;
      vif.drv_cb.tag_addr  <= idx[7:0];
      vif.drv_cb.tag_wdata <= t;
      @(vif.drv_cb);
      vif.drv_cb.tag_we    <= 1'b0;
      scb.set_ref_tag(idx, t);
    endtask

    task wait_cycles(int n);
      repeat (n) @(vif.drv_cb);
    endtask
  endclass

endpackage
