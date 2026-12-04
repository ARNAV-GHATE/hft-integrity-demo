# Hardware and verification track: the Integrity Verification Unit (IVU)

The IVU sits between weight memory and the compute array. Weights stream in on AXI4-Stream,
and each block gets a CRC-32 or SipHash-2-4 tag that is compared with a reference tag in trusted
storage. A block that fails raises `integrity_fail` and can halt trading. It is configured over
AXI4-Lite, with a write-once, never-readable key register.

```
            AXI4-Lite (config, status, write-only key)          trusted tag port
                         │                                            │
 weights ──AXI4-Stream──►│ ┌─────────────┐   ┌──────────────┐  ┌──────▼──────┐
  (TLAST = block end)    ├►│ CRC-32 core │──►│              │◄─│ reference   │
                         │ └─────────────┘   │   verdict    │  │ tag SRAM    │
                         ├►┌─────────────┐   │  (+ length   │  └─────────────┘
                         │ │SipHash core │──►│    check)    │──► integrity_fail, halt_trading
                         │ └─────────────┘   └──────┬───────┘
                         └►  block FIFO  ──────────►│ cut-through: forward now (detect-after-use)
                                                    │ store-and-forward: forward after the verdict,
                                                    ▼ optionally drop failed blocks ──AXI4-Stream──► compute
```

## Files by week

| Week | Files |
|---|---|
| 2 | `rtl/crc32_core.sv` (64 bit/cycle, zlib-compatible), `rtl/siphash24_core.sv` (1 round/cycle, 2W+6 cycles/block), `dpi/ivu_ref.c` (C reference model + GF(2) CRC forger), `tb/cores/tb_cores.sv` (directed tests) |
| 3 | `rtl/ivu_top.sv` (AXI4-Stream in/out, AXI4-Lite registers, trusted tag port, FIFO, verdict queue); UVM: `tb/axil` (reused agent), `tb/axis` (stream agents), `tb/env` (scoreboard, coverage, latency, env) |
| 4 | `tb/tests/ivu_seq_lib.sv`: random, **attack-replay** (software flip sets), **CRC-evading** (forged in C), length forgery, key, drop/halt; `tb/sva/ivu_sva.sv` (14 assertions, 6 covers) |
| 5 | Coverage closure (illegal bin for "CRC catches a forged block"); `ivu_latency_test` → `results/latency_cycles.csv`; `syn/` (sv2v + Yosys on NanGate45, OpenROAD-flow-scripts config) |
| 6 | `scripts/regress.py` → `results/regress_report.md` + `coverage_report.md`; `scripts/bugs.py` → `results/bugs_report.md`; `docs/nvdla_placement.md` |

## Results (from the included runs)

| | |
|---|---|
| Week 2 cores | 671 checks against the C model, 0 errors; SipHash exactly 2W+6 cycles/block |
| Regression | **20/20 UVM runs pass** (8 tests, 3 seeds); ~10,600 scoreboard checks and 54 intent checks per full run |
| Functional coverage | **100%** in the full test (98.75–100% across seeds) |
| Attack replay | Every software flip set gives the same CRC/SipHash verdict counts in RTL as in Python |
| CRC-evading | CRC-32 misses 100% of forged blocks at 64 B, 256 B and 1 KB; SipHash flags 100% |
| Length forgery | A one-word-longer block with the same CRC is caught only by the length check |
| Bug injection | **4/4 detected**: readable key, lock bypass, early store-and-forward release, missing length check (`results/bugs_report.md`) |
| Measured cycles | CRC-32: W cycles/block, verdict 1 cycle after TLAST; SipHash: 2W+6 cycles/block, verdict 8 cycles after TLAST |
| NanGate45 area | CRC-32 1,447 µm²; SipHash 10,161 µm² (7.0×); full IVU 81,183 µm² (flop memories) |

## Running it

```bash
cd sim
make vl_uvm                        # once: Verilator-compatible UVM package
make cores                         # Week 2
make run TEST=ivu_full_test        # everything in one run
make run TEST=ivu_rand_test SEED=5 PLUSARGS=+ROUNDS=50
make run TEST=ivu_drop_halt_test WAVES=1        # ivu.vcd
make regress && make bugs && make latency
make synth                         # needs yosys + sv2v
```

`ivu_replay_test` reads `tb/vectors/`, which `software/run_week4.py` writes. The vectors are
included, so the hardware track runs without the software track.

## Checking strategy

| Checker | Catches |
|---|---|
| Scoreboard + DPI-C model | Predicts each block's verdict from the observed input and current config/key; checks every output word, the drop policy, counters, and that key reads return 0 |
| Intent checks in sequences | The point of each scenario: e.g. "CRC-32 must miss all forged blocks", "the locked key must still be in use" |
| `ivu_sva` (bound) | AXI4-Stream rules, key unreadable / frozen after lock, no release before the verdict, dropped blocks never output, halt on fail, FIFO safety |
| `axil_protocol_sva` | AXI4-Lite handshake rules on the config port |
| Coverage | mode × forwarding × verdict, mode × block size, drop policy, length errors, scenario; an illegal bin fires if CRC-32 ever flags a forged block |
