# Bit-flip attacks and integrity defenses for an HFT inference model

Six weeks, two parallel tracks:

- **Software security** (`software/`): bit-flip attacks on an INT8 FI-2010 trading model, and the
  defenses against them.
- **Hardware and verification** (`hardware/`): an **Integrity Verification Unit (IVU)** in
  SystemVerilog that checks every weight block with CRC-32 or SipHash-2-4, verified with UVM.

The tracks don't depend on each other. Each has its own fallback inputs, so a slip in one never
blocks the other. They do connect in two places when both are available:

- `software/run_week4.py` exports its attack flip sets → `hardware/tb/vectors/` → **the UVM
  attack-replay test checks the IVU against the same flips** the software experiments used.
- `hardware` measures cycle counts → `hardware/results/latency_cycles.csv` → **the software
  latency model (Week 5) uses the measured numbers** instead of its defaults.

## What's in each week

| Week | Software security | Hardware and verification |
|---|---|---|
| 1 | Data, models, backtest: `hft_demo/model.py` | IVU spec, verification plan (yours) |
| 2 | Fault injector, T1 and T2, BFA check: `hft_demo/attacks.py`, `run_demo.py` | CRC-32 + SipHash RTL: `rtl/crc32_core.sv`, `rtl/siphash24_core.sv`; DPI-C model: `dpi/ivu_ref.c`; directed tests: `tb/cores/tb_cores.sv` |
| 3 | Defenses D2, D3, D5, D7 + recovery: `hft_demo/defenses.py`, `run_week3.py` | AXI wrappers: `rtl/ivu_top.sv`; UVM environment: `tb/axil`, `tb/axis`, `tb/env` |
| 4 | Directional and CRC-evading attacks (T3, T5 sweep, T6): `hft_demo/attacks_adv.py`, `run_week4.py` | Attack-replay + CRC-evading + random sequences: `tb/tests/ivu_seq_lib.sv`; assertions: `tb/sva/ivu_sva.sv` |
| 5 | Latency model, timing tests, E6: `hft_demo/latency.py`, `run_week5.py` | Coverage closure, cycle-latency test, NanGate45 synthesis + OpenROAD config: `syn/` |
| 6 | Statistics, figures, report: `hft_demo/stats.py`, `run_week6.py` → `results/report.md` | Regression + coverage report: `scripts/regress.py`; bug campaign: `scripts/bugs.py`; NVDLA study: `docs/nvdla_placement.md` |

## Quick start

```bash
# ---------------- software (Python 3.10+)
cd software
pip install -r requirements.txt
git clone --depth 1 https://github.com/zcakhaa/DeepLOB-Deep-Convolutional-Neural-Networks-for-Limit-Order-Books dl
unzip dl/data/data.zip -d data/            # 4 FI-2010 .txt files directly inside data/
python run_demo.py      # Week 2   (~15 s after the first run)
python run_week3.py     # Week 3   defenses + E1
python run_week4.py     # Week 4   T3/T5/T6, E4/E5, exports hardware vectors
python run_week5.py     # Week 5   latency model, timing, E6
python run_week6.py     # Week 6   5 seeds, CIs, figures -> results/report.md

# ---------------- hardware (Verilator >= 5.054 for UVM; or Questa/VCS/Xcelium)
cd hardware/sim
make vl_uvm             # fetch the Verilator-compatible UVM package (once)
make cores              # Week 2 directed core tests
make run TEST=ivu_full_test
make regress            # all tests x 3 seeds -> results/regress_report.md, coverage_report.md
make bugs               # bug-injection campaign -> results/bugs_report.md
make latency            # -> results/latency_cycles.csv (read by software/run_week5.py)
make synth              # Yosys + NanGate45 area (needs yosys + sv2v)
```

## Headline results (from the included runs)

Software results were re-run on 4 Dec 2026 (`software/results/`). Hardware results are from the
Verilator 5.054 run of 19 Nov 2026; rerun `make regress` to regenerate `hardware/results/`.

**Software (FI-2010, INT8 MLP; `software/results/report.md`, 5 seeds)**
- **H1:** the gradient-guided BFA collapses the model in a median of 6 flips (4/5 seeds). 100
  random flips leave macro-F1 at 0.453 against 0.472 clean.
- **H2/H3:** the directional attack T3 forces "buy before a fall" on 97.7% of falling inputs. The
  stealthy T6 keeps 84% and evades D2 activation checks in 5/5 runs; the D7 pre-trade risk check
  caught it in 5/5 in this run (an earlier run with a differently trained model evaded D7 in 4/5).
- **H4:** the CRC-evading T5 costs 6.3× the flips (7.5× at 64 B blocks down to 2.3× at 4 KB). CRC-32
  catches 0%, and SipHash-2-4 catches 100%.
- **H5:** with load-time-only checks, a flip is used by ~1.2×10⁸ inferences per trading day. A 1 s
  scrub cuts that to ~5,000, and inline store-and-forward cuts it to 0.
- **H6:** SipHash store-and-forward fits a 1 µs budget only with ≥2 lanes on the MLP (4 for a
  DeepLOB-size model), at ≤1 KB blocks.

**Hardware (IVU; `hardware/results/`)**
- Week 2 cores: 671 checks against the DPI-C model, 0 errors.
- UVM regression: **20/20 runs pass**, with **100% functional coverage** in the full test and
  ~10,600 scoreboard checks per run.
- Replaying the software flip sets in RTL gives the same verdicts as Python. CRC-32 misses every
  forged block and SipHash catches every one.
- Bug-injection campaign: **4/4 injected RTL bugs detected**.
- Measured: CRC-32 at W cycles/block, SipHash at 2W+6. NanGate45 area: CRC-32 1,447 µm², SipHash
  10,161 µm² (7×).

## What was not run here

- **OpenROAD place and route.** `hardware/syn/orfs/` has a ready `config.mk` and `constraint.sdc`,
  and `make orfs` runs the flow in the official Docker image. The area numbers are from Yosys +
  ABC mapped to the NanGate45 library, not from a placed design, so there are no post-route timing
  figures yet.
- **NVDLA integration.** `hardware/docs/nvdla_placement.md` is an analytical study grounded in
  this project's measured cycle counts and areas. It is not a simulation.
- **Commercial simulators.** Makefile targets for Questa, VCS and Xcelium exist, but only the
  Verilator flow was executed.
