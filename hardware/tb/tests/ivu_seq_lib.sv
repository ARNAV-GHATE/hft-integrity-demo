// =============================================================================
// ivu_seq_lib.sv - Sequences
// -----------------------------------------------------------------------------
// Leaf sequences drive one bus. Virtual sequences (ivu_*_vseq) combine config
// writes, trusted tag loading and weight streaming into scenarios. All data
// checking is in the scoreboard; vseqs additionally assert the *scenario intent*
// (e.g. "CRC-32 must miss every forged block, SipHash must catch every one").
// =============================================================================

class axil_rw_seq extends uvm_sequence #(axil_seq_item);
  `uvm_object_utils(axil_rw_seq)
  bit        write;
  bit [7:0]  addr;
  bit [31:0] data;
  bit [3:0]  strb = 4'hF;
  bit [1:0]  resp;
  function new(string name = "axil_rw_seq"); super.new(name); endfunction
  task body();
    req = axil_seq_item::type_id::create("req");
    start_item(req);
    if (!req.randomize()) `uvm_error("SEQ", "randomize failed")
    req.write = write; req.addr = addr; req.data = data; req.strb = strb;
    finish_item(req);
    data = req.data; resp = req.resp;
  endtask
endclass

class axis_blk_seq extends uvm_sequence #(axis_block);
  `uvm_object_utils(axis_blk_seq)
  bit [63:0] words[];
  function new(string name = "axis_blk_seq"); super.new(name); endfunction
  task body();
    req = axis_block::type_id::create("blk");
    start_item(req);
    req.data = words;
    finish_item(req);
  endtask
endclass

typedef bit [63:0] word_q_t[$];

// =============================================================================
class ivu_base_vseq extends uvm_sequence;
  `uvm_object_utils(ivu_base_vseq)
  ivu_env      env;
  bit [127:0]  key;
  bit [31:0]   ctrl;            // last value written to CTRL (without CLR)
  int unsigned failures;

  function new(string name = "ivu_base_vseq"); super.new(name); endfunction

  // ---------------- register access
  task wr(bit [7:0] a, bit [31:0] d);
    axil_rw_seq s = axil_rw_seq::type_id::create("wr");
    s.write = 1; s.addr = a; s.data = d;
    s.start(env.axil.sqr, this);
  endtask

  task rd(bit [7:0] a, output bit [31:0] d);
    axil_rw_seq s = axil_rw_seq::type_id::create("rd");
    s.write = 0; s.addr = a;
    s.start(env.axil.sqr, this);
    d = s.data;
  endtask

  task configure(bit mode, bit fwd, int unsigned words, bit drop = 0, bit halt = 0);
    wr(A_BLKSZ, words);
    ctrl = {26'b0, drop, halt, 1'b0, fwd, mode, 1'b1};
    wr(A_CTRL, ctrl);
  endtask

  task set_key(bit [127:0] k);
    for (int i = 0; i < 4; i++) wr(A_KEY0 + 8'(4 * i), k[32 * i +: 32]);
    if (env.scb.key_locked) begin
      // the IVU ignores key writes after LOCK; keep enrolling with the locked key
      key = env.scb.key;
      `uvm_info("VSEQ", "key is locked - write ignored, still using the locked key", UVM_MEDIUM)
    end else key = k;
  endtask

  task lock_key();
    wr(A_CTRL, ctrl | 32'h8);
  endtask

  task clr();
    wr(A_CTRL, ctrl | 32'h100);       // CLR: block index and counters to 0
  endtask

  // ---------------- trusted enrollment: reference tags from the golden image
  task enroll(const ref word_q_t img, input int unsigned words, input bit mode);
    bit [63:0] blk[];
    for (int b = 0; b * words < img.size(); b++) begin
      blk = new[words];
      foreach (blk[i]) blk[i] = img[b * words + i];
      env.load_tag(b, ivu_ref::tag(blk, mode, key));
    end
  endtask

  // ---------------- stream an image as blocks
  task send(const ref word_q_t img, input int unsigned words);
    axis_blk_seq s;
    for (int b = 0; b * words < img.size(); b++) begin
      s = axis_blk_seq::type_id::create("blk");
      s.words = new[words];
      foreach (s.words[i]) s.words[i] = img[b * words + i];
      s.start(env.axis_in.sqr, this);
    end
  endtask

  task send_block(bit [63:0] w[]);
    axis_blk_seq s = axis_blk_seq::type_id::create("blk");
    s.words = w;
    s.start(env.axis_in.sqr, this);
  endtask

  // ---------------- wait until the IVU is idle and the output has drained
  task drain();
    bit [31:0] st;
    int        n = 0;
    env.wait_cycles(10);
    do begin
      rd(A_STATUS, st);
      n++;
    end while (st[0] && n < 2000);
    if (st[0]) `uvm_error("VSEQ", "IVU still busy after drain timeout")
    env.wait_cycles(5);
  endtask

  task expect_counts(int unsigned ok, int unsigned bad, string what);
    bit [31:0] o, b;
    rd(A_OK, o); rd(A_BAD, b);
    if (o != ok || b != bad) begin
      failures++;
      `uvm_error("INTENT", $sformatf("%s: OK_CNT=%0d BAD_CNT=%0d, intended %0d/%0d", what, o, b, ok, bad))
    end else
      `uvm_info("INTENT", $sformatf("%s: %0d passed, %0d flagged - as intended", what, o, b), UVM_LOW)
  endtask

  // ---------------- image helpers
  function void rand_image(ref word_q_t img, input int unsigned n);
    img.delete();
    repeat (n) img.push_back({$urandom(), $urandom()});
  endfunction

  function void flip(ref word_q_t img, input int unsigned word, input int unsigned bit_i);
    img[word][bit_i] = ~img[word][bit_i];
  endfunction

  function bit [127:0] rand_key();
    return {$urandom(), $urandom(), $urandom(), $urandom()};
  endfunction
endclass

// =============================================================================
// Smoke: each mode, both forwarding modes, 16 blocks with 2 tampered
// =============================================================================
class ivu_smoke_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_smoke_vseq)
  function new(string name = "ivu_smoke_vseq"); super.new(name); endfunction
  task body();
    word_q_t gold, bad;
    for (int mode = 0; mode < 2; mode++)
      for (int fwd = 0; fwd < 2; fwd++) begin
        g_scenario = SC_RANDOM_FLIP;
        configure(mode, fwd, 8);
        if (mode) set_key(rand_key());
        clr();
        rand_image(gold, 16 * 8);
        enroll(gold, 8, mode);
        bad = gold;
        flip(bad, 3 * 8 + 2, 63);     // sign bit of a weight in block 3
        flip(bad, 9 * 8 + 7, 5);      // block 9
        send(bad, 8);
        drain();
        expect_counts(14, 2, $sformatf("smoke %s %s", mode ? "SipHash" : "CRC-32",
                                       fwd ? "store-and-forward" : "cut-through"));
      end
  endtask
endclass

// =============================================================================
// Constrained random: configuration, block size, tampering, length errors,
// input gaps and output back-pressure all randomized per round
// =============================================================================
class ivu_rand_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_rand_vseq)
  int unsigned rounds = 12;
  function new(string name = "ivu_rand_vseq"); super.new(name); endfunction
  task body();
    int unsigned sizes[7] = '{8, 16, 32, 64, 128, 256, 512};
    word_q_t gold, img;
    bit [63:0] blk[];
    for (int r = 0; r < rounds; r++) begin
      bit mode = $urandom_range(0, 1), fwd = $urandom_range(0, 1);
      bit drop = $urandom_range(0, 1), halt = $urandom_range(0, 1);
      int unsigned words = sizes[$urandom_range(0, 6)];
      int unsigned nblk  = $urandom_range(3, (words >= 256) ? 6 : 24);
      int unsigned nbad = 0;
      env.axis_in.cfg.gap_pct    = $urandom_range(0, 1) ? 0 : $urandom_range(5, 40);
      env.axis_out.cfg.ready_pct = $urandom_range(0, 1) ? 100 : $urandom_range(30, 90);
      configure(mode, fwd, words, drop, halt);
      if (mode) set_key(rand_key());
      clr();
      rand_image(gold, nblk * words);
      enroll(gold, words, mode);
      img = gold;
      for (int b = 0; b < nblk; b++) begin
        blk = new[words];
        foreach (blk[i]) blk[i] = img[b * words + i];
        case ($urandom_range(0, 9))
          0, 1, 2: begin                                    // 1-3 random bit flips
            g_scenario = SC_RANDOM_FLIP;
            repeat ($urandom_range(1, 3)) begin
              int unsigned w = $urandom_range(0, words - 1);
              blk[w][$urandom_range(0, 63)] ^= 1'b1;
            end
            nbad++;
          end
          3: begin                                          // wrong length
            g_scenario = SC_LEN_ERR;
            blk = new[words + ($urandom_range(0, 1) ? 1 : -1)](blk);
            nbad++;
          end
          default: g_scenario = SC_CLEAN;
        endcase
        send_block(blk);
      end
      drain();
      expect_counts(nblk - nbad, nbad, $sformatf("round %0d: %s %s%s, %0d B blocks", r,
                    mode ? "SipHash" : "CRC-32", fwd ? "S&F" : "cut-through", (fwd && drop) ? "+drop" : "",
                    words * 8));
      wr(A_STATUS, 32'h6);                                  // clear FAIL and HALT
    end
    env.axis_in.cfg.gap_pct = 0;
    env.axis_out.cfg.ready_pct = 100;
  endtask
endclass

// =============================================================================
// Attack replay: the exact flip sets from the software experiments
// (software/run_week4.py exports them to tb/vectors)
// =============================================================================
class ivu_replay_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_replay_vseq)
  string dir = "../tb/vectors";
  function new(string name = "ivu_replay_vseq"); super.new(name); endfunction

  function bit load_hex(input string path, ref word_q_t img);
    int fd = $fopen(path, "r");
    bit [63:0] w;
    img.delete();
    if (fd == 0) return 0;
    while ($fscanf(fd, "%h", w) == 1) img.push_back(w);
    $fclose(fd);
    return 1;
  endfunction

  task body();
    word_q_t gold, img;
    string   name;
    int      blk_bytes, crc_n, sip_n, tamp_n, fd;
    void'($value$plusargs("VEC_DIR=%s", dir));
    if (!load_hex({dir, "/golden.hex"}, gold)) begin
      `uvm_warning("REPLAY", {"no vectors in ", dir, " - run software/run_week4.py first; skipping"})
      return;
    end
    fd = $fopen({dir, "/expected.txt"}, "r");
    if (fd == 0) `uvm_fatal("REPLAY", "expected.txt missing")
    g_scenario = SC_REPLAY;
    key = 128'h0F0E0D0C0B0A0908_0706050403020100;              // software export key 00..0f
    while ($fscanf(fd, "%s %d %d %d %d", name, blk_bytes, crc_n, sip_n, tamp_n) == 5) begin
      if (!load_hex({dir, "/", name, ".hex"}, img)) `uvm_fatal("REPLAY", {"missing ", name})
      for (int mode = 0; mode < 2; mode++) begin
        int unsigned words = blk_bytes / 8, nblk = gold.size() / words;
        int unsigned exp_bad = mode ? sip_n : crc_n;
        configure(mode, 1, words);
        if (mode) set_key(key);
        clr();
        enroll(gold, words, mode);
        send(img, words);
        drain();
        expect_counts(nblk - exp_bad, exp_bad, $sformatf("replay %-12s %4d B blocks %-7s (software: %0d tampered)",
                      name, blk_bytes, mode ? "SipHash" : "CRC-32", tamp_n));
      end
    end
    $fclose(fd);
  endtask
endclass

// =============================================================================
// CRC-evading attack built in hardware-land with the DPI-C GF(2) forger:
// CRC-32 must miss every forged block, SipHash must flag every one.
// =============================================================================
class ivu_crc_evade_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_crc_evade_vseq)
  function new(string name = "ivu_crc_evade_vseq"); super.new(name); endfunction
  task body();
    int unsigned sizes[3] = '{8, 32, 128};
    word_q_t gold, img;
    g_scenario = SC_CRC_EVADE;
    foreach (sizes[si]) begin
      int unsigned words = sizes[si], nblk = (words == 128) ? 6 : 16, nforged = 0, ncomp = 0;
      rand_image(gold, nblk * words);
      img = gold;
      for (int b = 0; b < nblk; b += 2) begin                 // forge every other block
        int n;
        ivu_forge_reset(words);
        for (int i = 0; i < words; i++) ivu_forge_set_word(i, gold[b * words + i]);
        begin                                                 // two malicious sign-bit flips,
          int b1 = $urandom_range(0, words * 8 - 1);          // in two different bytes so
          int b2 = (b1 + 1 + $urandom_range(0, words * 8 - 2)) % (words * 8);   // they can't cancel
          ivu_forge_flip(b1, 7);
          ivu_forge_flip(b2, 7);
        end
        n = ivu_forge_solve(3);                               // compensate in bits 0-1
        if (n < 0) `uvm_fatal("FORGE", "no compensation found")
        for (int i = 0; i < words; i++) img[b * words + i] = ivu_forge_get_word(i);
        nforged++; ncomp += n;
      end
      `uvm_info("FORGE", $sformatf("%0d B blocks: %0d forged blocks, %0d compensating flips (%.1f per block)",
                words * 8, nforged, ncomp, real'(ncomp) / nforged), UVM_LOW)
      for (int mode = 0; mode < 2; mode++) begin
        configure(mode, 1, words);
        if (mode) set_key(rand_key());
        clr();
        enroll(gold, words, mode);
        send(img, words);
        drain();
        if (mode) expect_counts(nblk - nforged, nforged, $sformatf("CRC-evading, %0d B, SipHash catches all", words * 8));
        else      expect_counts(nblk, 0, $sformatf("CRC-evading, %0d B, CRC-32 misses all", words * 8));
      end
    end
    length_forgery();
  endtask

  // A block one word LONGER than BLKSZ whose CRC equals the golden block's CRC:
  // the tag comparison passes, so only the IVU's length check can flag it.
  task length_forgery();
    word_q_t   gold;
    bit [63:0] blk[];
    bit [31:0] c;
    g_scenario = SC_LEN_ERR;
    configure(0, 1, 8);
    clr();
    rand_image(gold, 8 * 8);
    enroll(gold, 8, 0);
    for (int b = 0; b < 8; b++) begin
      blk = new[8];
      foreach (blk[i]) blk[i] = gold[b * 8 + i];
      if (b % 4 == 1) begin
        c = ivu_ref::crc(blk);
        blk = new[9](blk);
        blk[8] = ivu_crc_append_word(c, c);
        if (ivu_ref::crc(blk) != c) `uvm_fatal("FORGE", "append forgery did not preserve the CRC")
      end
      send_block(blk);
    end
    drain();
    expect_counts(6, 2, "length forgery (same CRC, one extra word): caught by the length check only");
  endtask
endclass

// =============================================================================
// Key handling: write-only, write-once after LOCK, never readable
// =============================================================================
class ivu_key_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_key_vseq)
  function new(string name = "ivu_key_vseq"); super.new(name); endfunction
  task body();
    bit [127:0] k1 = rand_key(), k2 = rand_key();
    bit [31:0]  d;
    word_q_t    gold;
    g_scenario = SC_KEY;
    configure(1, 1, 8);
    set_key(k1);
    for (int i = 0; i < 4; i++) rd(A_KEY0 + 8'(4 * i), d);    // scoreboard: must read 0
    lock_key();
    rd(A_STATUS, d);
    if (!d[3]) begin failures++; `uvm_error("INTENT", "KEY_LOCKED not set after lock") end
    for (int i = 0; i < 4; i++) wr(A_KEY0 + 8'(4 * i), k2[32 * i +: 32]);   // must be ignored
    wr(A_CTRL, ctrl);                                         // LOCK=0 written: must stay locked
    rd(A_STATUS, d);
    if (!d[3]) begin failures++; `uvm_error("INTENT", "key unlocked by a CTRL write") end
    for (int i = 0; i < 4; i++) rd(A_KEY0 + 8'(4 * i), d);
    key = k1;                                                 // the IVU must still use k1
    clr();
    rand_image(gold, 16 * 8);
    enroll(gold, 8, 1);
    send(gold, 8);
    drain();
    expect_counts(16, 0, "locked key k1 still in use after overwrite attempt");
  endtask
endclass

// =============================================================================
// Store-and-forward with DROP_BAD and HALT_EN: bad blocks never leave the IVU,
// halt_trading asserts and is cleared by W1C
// =============================================================================
class ivu_drop_halt_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_drop_halt_vseq)
  function new(string name = "ivu_drop_halt_vseq"); super.new(name); endfunction
  task body();
    word_q_t gold, img;
    bit [31:0] st;
    for (int mode = 0; mode < 2; mode++) begin
      g_scenario = SC_RANDOM_FLIP;
      env.axis_out.cfg.ready_pct = 60;
      configure(mode, 1, 16, 1, 1);
      if (mode) set_key(rand_key());
      clr();
      rand_image(gold, 12 * 16);
      enroll(gold, 16, mode);
      img = gold;
      flip(img, 2 * 16, 7); flip(img, 7 * 16 + 15, 62); flip(img, 11 * 16 + 4, 0);
      send(img, 16);
      drain();
      expect_counts(9, 3, $sformatf("drop+halt %s", mode ? "SipHash" : "CRC-32"));
      rd(A_STATUS, st);
      if (!st[2] || env.vif.halt_trading !== 1'b1) begin
        failures++; `uvm_error("INTENT", "halt_trading not asserted after a bad block")
      end
      wr(A_STATUS, 32'h6);
      env.wait_cycles(2);
      if (env.vif.halt_trading !== 1'b0) begin
        failures++; `uvm_error("INTENT", "halt_trading not cleared by W1C")
      end
    end
    env.axis_out.cfg.ready_pct = 100;
  endtask
endclass

// =============================================================================
// Latency: saturated stream, no back-pressure, every mode x block size
// =============================================================================
class ivu_latency_vseq extends ivu_base_vseq;
  `uvm_object_utils(ivu_latency_vseq)
  function new(string name = "ivu_latency_vseq"); super.new(name); endfunction
  task body();
    int unsigned sizes[4] = '{8, 32, 128, 512};
    word_q_t gold;
    env.axis_in.cfg.gap_pct = 0;
    env.axis_out.cfg.ready_pct = 100;
    g_scenario = SC_CLEAN;
    foreach (sizes[i])
      for (int mode = 0; mode < 2; mode++) begin
        configure(mode, 1, sizes[i]);
        if (mode) set_key(rand_key());
        clr();
        rand_image(gold, 6 * sizes[i]);
        enroll(gold, sizes[i], mode);
        env.lat.enabled = 1;
        env.lat.restart();
        send(gold, sizes[i]);
        drain();
        env.lat.enabled = 0;
      end
  endtask
endclass
