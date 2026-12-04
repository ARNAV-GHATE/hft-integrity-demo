"""Week 5: analytical latency model, measured timing tests, and experiment group E6
(verification schedule vs exposure window, i.e. the TOCTOU trade-off of H5/H6).

    python run_week5.py
"""
import csv
import os

import numpy as np
import torch

from hft_demo.common import OUT, ROOT, Ctx, banner
from hft_demo.defenses import WeightGuard, forward_trace, predictions
from hft_demo.latency import (CheckerModel, added_latency_ns, buffer_bytes, exposure_sim,
                              load_measured, time_ns)
from hft_demo.model import evaluate
from run_week3 import make_d2, make_d7

F_MHZ = 250.0          # FPGA-class clock for the IVU
BUDGET_NS = 1000.0     # illustrative tick-to-trade budget for the model + checks
BLOCKS = [64, 128, 256, 512, 1024, 2048, 4096]
MODELS = {"MLP (this study)": None, "DeepLOB-size (~143 KB)": 143_000}


def main():
    ctx = Ctx()
    res = {}
    measured = load_measured(os.path.join(os.path.dirname(ROOT), "hardware", "results",
                                          "latency_cycles.csv"))
    src = "UVM-measured cycle counts" if measured["siphash"] else "RTL-derived default cycle counts"
    MODELS["MLP (this study)"] = len(ctx.golden)

    # ------------------------------------------------------------------ analytical model
    banner(f"1. Analytical added latency at {F_MHZ:.0f} MHz  ({src})")
    rows = []
    for mname, nbytes in MODELS.items():
        print(f"\n{mname}: {nbytes:,} weight bytes, stream time {nbytes/8/F_MHZ*1e3:,.0f} ns")
        print(f"{'block':>6s} | {'CRC S&F':>8s} | {'SipHash S&F, lanes 1 / 2 / 4':^30s} | {'buffer':>7s}")
        for b in BLOCKS:
            crc = added_latency_ns(nbytes, b, "crc32", "inline", "store-and-forward", F_MHZ, 1, measured)
            sip = [added_latency_ns(nbytes, b, "siphash", "inline", "store-and-forward", F_MHZ, k, measured)
                   for k in (1, 2, 4)]
            for mode, lanes, v in [("crc32", 1, crc)] + [("siphash", k, s) for k, s in zip((1, 2, 4), sip)]:
                rows.append({"model": mname, "bytes": nbytes, "block": b, "mode": mode, "lanes": lanes,
                             "forwarding": "store-and-forward", "added_ns": v,
                             "fits_budget": v <= BUDGET_NS, "buffer_bytes": buffer_bytes(b, "store-and-forward")})
            mark = lambda v: f"{v:8.0f}{'' if v <= BUDGET_NS else '*'}"
            print(f"{b:6d} | {mark(crc)} | {mark(sip[0])} {mark(sip[1])} {mark(sip[2])}   | {b:6d}B")
    print(f"\nadded ns on the critical path; * = exceeds the {BUDGET_NS:.0f} ns budget. "
          f"Cut-through adds {added_latency_ns(1, 64, 'crc32', 'inline', 'cut-through', F_MHZ):.0f} ns "
          f"but detects only after use. Load-time and scrub schedules add 0 ns.")
    # H6: largest block that fits for SipHash store-and-forward
    h6 = {}
    for mname in MODELS:
        for k in (1, 2, 4):
            ok = [r["block"] for r in rows if r["model"] == mname and r["mode"] == "siphash"
                  and r["lanes"] == k and r["fits_budget"]]
            h6[f"{mname} lanes={k}"] = max(ok) if ok else None
    print("\nH6 - largest block size where SipHash store-and-forward fits the budget:")
    for k, v in h6.items():
        print(f"   {k:34s}: {str(v) + ' B' if v else 'none'}")
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, "latency_model.csv"), "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=list(rows[0])); w.writeheader(); w.writerows(rows)
    res["analytical"] = {"f_mhz": F_MHZ, "budget_ns": BUDGET_NS, "source": src, "h6": h6}

    # ------------------------------------------------------------------ measured software timing
    banner("2. Timing tests: measured software cost per inference (Python, median of 200, 20 warm-up)")
    d2, d7 = make_d2(ctx), make_d7(ctx)
    x1 = torch.from_numpy(ctx.test[0][0][:1])
    g3 = WeightGuard("crc32", 64); g3.enroll(ctx.qm)
    g5 = WeightGuard("siphash", 64); g5.enroll(ctx.qm)
    pred_day = predictions(ctx.qm, ctx.test[:1])[0][:5000]
    mid_day = ctx.test[0][2][:5000]
    with torch.no_grad():
        timings = {
            "model inference (batch 1)": time_ns(lambda: ctx.qm.forward(x1)),
            "D2 activation check": time_ns(lambda: d2.flags(ctx.qm, ctx.test[0][0][:1])),
            "D3 CRC-32 full weight check": time_ns(lambda: g3.check(ctx.qm), repeats=50),
            "D5 SipHash full weight check": time_ns(lambda: g5.check(ctx.qm), repeats=10, warmup=2),
            "D7 risk check (5,000 orders)": time_ns(lambda: d7.breach(pred_day, mid_day), repeats=50),
        }
    base = timings["model inference (batch 1)"][0]
    for k, (med, p99) in timings.items():
        print(f"{k:32s} median {med/1e3:10.1f} us   p99 {p99/1e3:10.1f} us   ({med/base:7.1f}x inference)")
    print("Python numbers show relative cost only; HFT-relevant numbers come from the hardware model above.")
    res["timing_ns"] = {k: {"median": v[0], "p99": v[1]} for k, v in timings.items()}

    # ------------------------------------------------------------------ E6
    banner("3. E6: verification schedule vs exposure (flip lands after load-time check)")
    t3_log = None
    wk4 = os.path.join(OUT, "week4.json")
    attacked = ctx.apply(ctx.bfa_log(25))
    loss_total = ctx.clean["pnl"] - evaluate(attacked, ctx.test)["pnl"]
    n_inf = sum(len(t[1]) for t in ctx.test)
    loss_per_inf = loss_total / n_inf
    rate, horizon = 10_000.0, 6.5 * 3600            # 10k inferences/s over one trading day
    n_blocks = int(np.ceil(len(ctx.golden) / 64))
    scrub_dur = n_blocks * CheckerModel("siphash").cycles_per_block(64) / (F_MHZ * 1e6)
    print(f"T2 damage: {loss_per_inf:.2e} PnL units per corrupted inference; "
          f"{rate:,.0f} inferences/s; one SipHash scrub pass = {scrub_dur*1e6:.1f} us")
    configs = [("inline", None, "store-and-forward"), ("inline", None, "cut-through")] + \
              [("scrub", s, "-") for s in (1e-3, 1e-2, 1e-1, 1.0, 10.0, 60.0)] + [("load", None, "-")]
    e6 = []
    print(f"{'schedule':10s} {'interval':>9s} {'forwarding':>18s} | {'corrupted inferences':>26s} | "
          f"{'expected PnL loss':>18s} | added ns")
    for sched, s, fw in configs:
        means = []
        for seed in range(5):
            n = exposure_sim(sched, s, rate, horizon, 2000, np.random.default_rng(seed),
                             scrub_duration_s=scrub_dur, forwarding=fw)
            means.append(n.mean())
        m, ci = np.mean(means), 1.96 * np.std(means, ddof=1) / np.sqrt(len(means))
        add = added_latency_ns(len(ctx.golden), 64, "siphash", sched, fw, F_MHZ, 4) if sched == "inline" else 0.0
        e6.append({"schedule": sched, "interval_s": s, "forwarding": fw, "corrupted_mean": m,
                   "corrupted_ci95": ci, "pnl_loss": m * loss_per_inf, "added_ns": add})
        iv = f"{s:g}s" if s else "-"
        print(f"{sched:10s} {iv:>9s} {fw:>18s} | {m:16,.1f} +/- {ci:7,.1f} | {m*loss_per_inf:18.4f} | {add:7.0f}")
    res["E6"] = e6
    ctx.save("week5.json", res)
    print("\nsaved results/week5.json and results/latency_model.csv")


if __name__ == "__main__":
    main()
