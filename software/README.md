# Software security track

Bit-flip attacks on an INT8 trading model trained on FI-2010 (days 1–7 train, 8–10 test,
horizon k = 50), and the defenses against them. Weeks 1–2 are the demo you already presented;
Weeks 3–6 build on the same code and the same model.

## Files

| File | Week | What it does |
|---|---|---|
| `hft_demo/model.py` | 1 | FI-2010 loading, 144-64-32-3 MLP, INT8 quantization, drift-adjusted backtest |
| `hft_demo/integrity.py` | 2 | CRC-32 and SipHash-2-4 per-block tags (official test vectors checked) |
| `hft_demo/attacks.py` | 2 | `FaultInjector`, T1 random flips, T2 BFA, T5 GF(2) CRC compensation |
| `run_demo.py` | 2 | The Week 2 demo, unchanged |
| `hft_demo/defenses.py` | 3 | **D2** activation ranges, **D3/D5** `WeightGuard` (CRC/SipHash, schedule, recovery), **D7** pre-trade risk check |
| `run_week3.py` | 3 | Calibration, **E1** (false alarms, memory/time overhead), detection preview, recovery comparison |
| `hft_demo/attacks_adv.py` | 4 | **T3** directional BFA, **T6** stealthy variant (evades D2 + D7), T5 for any block size, hardware vector export |
| `run_week4.py` | 4 | **E4** (T3 down→up and up→down), T6, **E5** (T5 overhead vs block size 64 B–4 KB) |
| `hft_demo/latency.py` | 5 | Analytical IVU latency model (reads the hardware-measured cycles if present), TOCTOU simulator, timing helper |
| `run_week5.py` | 5 | Added ns per block size / lanes, H6 answer, measured Python timings, **E6** exposure vs scrub interval |
| `hft_demo/stats.py` | 6 | Student-t CIs, Wilson intervals |
| `run_week6.py` | 6 | Every attack × every defense over 5 seeds → `results/report.md`, `stats.json`, 5 figures |
| `hft_demo/common.py` | 3–6 | Shared setup and cached attack logs |

Every script prints numbered sections, which makes it easy to narrate on a recording, and
saves JSON to `results/`.

## Results from the included run (`results/*_output.txt`, `results/report.md`)

**Week 3 (E1 and recovery)**
- With D2 calibrated on two separate training splits, the clean test days raise **0/3** false
  alarms (per-inference flag rate 0.025%). D7 raises **0/3** false halts and keeps all of the
  PnL.
- Tag memory overhead: CRC-32 costs 6.3% at 64 B blocks and 0.1% at 4 KB; SipHash costs twice
  that.
- Recovery after T2: **reload** restores the clean model exactly. **Zero** removes the damage,
  but F1 falls to 0.214 because the 96-byte output layer gets wiped. **Halt** leaves PnL at 0
  until an operator acts.

**Week 4 (E4, T6, E5)**
- T3 pushes "down→up" from 23% to **98.5%** in 20 flips, but overall accuracy falls (48.5%→29.7%), so
  every defense catches it.
- **T6 (stealth penalties) still reaches 84% and evades D2.** In this run D7 still halts it (its
  forced buys break the position limit); an earlier run with a differently trained model also
  evaded D7 in 4/5 seeds. The weight checks (D3, D5) always see it. This is H3.
- T5 against CRC-32 costs **7.5×** the flips at 64 B blocks and only **2.3×** at 4 KB. SipHash
  catches it at every block size. This is H4.

**Week 5 (latency, E6)**
- At 250 MHz, SipHash store-and-forward fits a 1 µs budget only with **≥2 lanes on the MLP and 4
  lanes for a DeepLOB-size model, at ≤1 KB blocks**. With 1 lane it never fits. This is H6.
- Load-time-only checking lets a flip be used by ~1.2×10⁸ inferences in a trading day. A 1 s
  scrub cuts that to ~5,000, and inline store-and-forward cuts it to 0. This is H5.

**Week 6 (5 seeds, 95% CIs, Wilson intervals):** see `results/report.md`, which includes the
attack × defense table and a verdict on each of H1–H6.

## Honest limitations
- **T2 doesn't always collapse the model.** It does in 4 of 5 attack batches; in the fifth the
  greedy search plateaus at F1 ≈ 0.38. The report counts these runs instead of averaging them
  away.
- **D7's order-rate rule never fires.** The model trades on almost every event, so the
  calibrated limit is always above the maximum. Position limits and the drawdown kill switch do
  the work.
- **Python timings show relative cost only.** Nanosecond figures come from the hardware model,
  whose cycle counts were measured in RTL simulation.
