// =============================================================================
// axil_seq_item.sv - One AXI4-Lite read or write, with randomized timing knobs
// =============================================================================

class axil_seq_item extends uvm_sequence_item;

  // ---------------- payload ----------------
  rand bit                write;
  rand bit [AXIL_AW-1:0]  addr;
  rand bit [31:0]         data;     // wdata for writes, rdata returned for reads
  rand bit [3:0]          strb;
       bit [1:0]          resp;     // filled in by driver / monitor

  // ---------------- timing knobs (driver) ----------------
  rand int unsigned aw_delay;       // cycles before AWVALID
  rand int unsigned w_delay;        // cycles before WVALID (independent => reordering)
  rand int unsigned ar_delay;       // cycles before ARVALID
  rand int unsigned bready_delay;   // cycles of B back-pressure
  rand int unsigned rready_delay;   // cycles of R back-pressure

  // ---------------- observed by monitor ----------------
  longint unsigned resp_cycle;      // cycle in which BVALID/RVALID was first seen
  int              aw_w_order;      // +1 AW before W, 0 same cycle, -1 W before AW

  constraint c_addr_aligned_default { soft addr[1:0] == 2'b00; }
  constraint c_strb_default         { soft strb == 4'hF; }

  constraint c_delays {
    aw_delay     <= 8;  w_delay      <= 8;  ar_delay <= 8;
    bready_delay <= 8;  rready_delay <= 8;
    aw_delay     dist { 0 := 6, [1:2] := 3, [3:8] := 1 };
    w_delay      dist { 0 := 6, [1:2] := 3, [3:8] := 1 };
    ar_delay     dist { 0 := 6, [1:2] := 3, [3:8] := 1 };
    bready_delay dist { 0 := 6, [1:2] := 3, [3:8] := 1 };
    rready_delay dist { 0 := 6, [1:2] := 3, [3:8] := 1 };
  }

  `uvm_object_utils(axil_seq_item)

  function new(string name = "axil_seq_item");
    super.new(name);
  endfunction

  function string resp_str();
    case (resp)
      2'b00:   return "OKAY";
      2'b01:   return "EXOKAY";
      2'b10:   return "SLVERR";
      default: return "DECERR";
    endcase
  endfunction

  virtual function string convert2string();
    return $sformatf("%s addr=0x%02h data=0x%08h strb=%b resp=%s @cyc %0d",
                     write ? "WR" : "RD", addr, data, strb, resp_str(), resp_cycle);
  endfunction

  virtual function void do_copy(uvm_object rhs);
    axil_seq_item r;
    super.do_copy(rhs);
    if (!$cast(r, rhs)) `uvm_fatal("CAST", "do_copy: wrong type")
    write        = r.write;        addr         = r.addr;
    data         = r.data;         strb         = r.strb;
    resp         = r.resp;         aw_delay     = r.aw_delay;
    w_delay      = r.w_delay;      ar_delay     = r.ar_delay;
    bready_delay = r.bready_delay; rready_delay = r.rready_delay;
    resp_cycle   = r.resp_cycle;   aw_w_order   = r.aw_w_order;
  endfunction

  virtual function bit do_compare(uvm_object rhs, uvm_comparer comparer);
    axil_seq_item r;
    if (!$cast(r, rhs)) return 0;
    return super.do_compare(rhs, comparer) && write == r.write && addr == r.addr &&
           data == r.data && resp == r.resp && (!write || strb == r.strb);
  endfunction

endclass
