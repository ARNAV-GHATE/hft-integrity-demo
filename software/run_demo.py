"""Week-2 demo: bit-flip attacks on an INT8 trading model and integrity checks that catch them.

    python run_demo.py            # full run (~2-4 min on a laptop CPU)
    python run_demo.py --fast     # fewer seeds / flips, for a quick recording
"""
import argparse
import json
import os
import sys
import time

import numpy as np
import torch

from hft_demo.model import (CLASSES, HORIZON, QuantMLP, evaluate, load_fi2010, majority_f1,
                            train_mlp, MLP)
from hft_demo.attacks import FaultInjector, bfa, crc_compensation, random_flips
from hft_demo.integrity import BlockVerifier

ROOT = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(ROOT, "results")


def banner(title):
    print("\n" + "=" * 72 + f"\n  {title}\n" + "=" * 72, flush=True)


def fmt(m):
    return (f"accuracy {m['acc']*100:5.1f}%   macro-F1 {m['f1']:.3f}   "
            f"backtest PnL {m['pnl']:+9.3f}   wrong-direction trades {m['wrong_trades']:,}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fast", action="store_true")
    ap.add_argument("--block", type=int, default=64, help="integrity block size in bytes")
    args = ap.parse_args()
    torch.set_num_threads(max(1, os.cpu_count() or 1))
    os.makedirs(OUT, exist_ok=True)
    seeds = 3 if args.fast else 5
    n_bfa = 15 if args.fast else 25
    results = {}

    # ------------------------------------------------------------------ 1
    banner("1. Data and model  (FI-2010 limit order book, horizon k = %d)" % HORIZON)
    t0 = time.time()
    (xtr, ytr), test = load_fi2010(os.path.join(ROOT, "data"))
    print(f"train: days 1-7, {len(ytr):,} samples   test: days 8-10, "
          f"{sum(len(t[1]) for t in test):,} samples   ({time.time()-t0:.0f}s)")
    ckpt = os.path.join(OUT, "mlp_fp32.pt")
    fm = MLP()
    if os.path.exists(ckpt):
        fm.load_state_dict(torch.load(ckpt)); fm.eval()
    else:
        print("training 144-64-32-3 MLP ...", flush=True)
        fm = train_mlp(xtr, ytr); torch.save(fm.state_dict(), ckpt)
    qm = QuantMLP(fm)
    n_w = sum(t.numel() for t in qm.q.values())
    print(f"INT8 model: {n_w:,} weights = {n_w:,} bytes = {n_w*8:,} attackable bits")
    clean = evaluate(qm, test)
    fail_f1, maj = majority_f1(test)
    print("clean INT8  :", fmt(clean))
    print(f"failure line: macro-F1 <= {fail_f1:.3f} (always predicting majority class, {maj*100:.0f}% of test)")
    results["clean"] = clean
    results["failure_f1"] = fail_f1

    # ------------------------------------------------------------------ 2
    banner("2. Load-time integrity enrollment (tags kept in trusted storage)")
    golden = qm.to_bytes()
    crc = BlockVerifier("crc32", args.block); crc.enroll(golden)
    sip = BlockVerifier("siphash", args.block, key=os.urandom(16)); sip.enroll(golden)
    print(f"{len(crc.ref_tags)} blocks of {args.block} B   CRC-32 tags: unkeyed   "
          f"SipHash-2-4 tags: 128-bit secret key")
    print("clean model -> CRC flags", len(crc.verify(golden)), "blocks,  SipHash flags",
          len(sip.verify(golden)), "blocks")

    # ------------------------------------------------------------------ 3
    banner("3. T1 random bit flips (attacker tier A0: no knowledge)")
    ks = [1, 10, 100, 1000] if args.fast else [1, 5, 10, 50, 100, 500, 1000]
    rand_curve = []
    for k in ks:
        f1s, accs = [], []
        for s in range(seeds):
            m = qm.clone(); random_flips(m, k, np.random.default_rng(s))
            r = evaluate(m, test); f1s.append(r["f1"]); accs.append(r["acc"])
        rand_curve.append({"k": k, "f1_mean": float(np.mean(f1s)), "f1_min": float(np.min(f1s)),
                           "acc_mean": float(np.mean(accs))})
        print(f"k = {k:5d} random flips -> mean macro-F1 {np.mean(f1s):.3f} "
              f"(worst seed {np.min(f1s):.3f}), mean accuracy {np.mean(accs)*100:5.1f}%", flush=True)
    results["random"] = rand_curve

    # ------------------------------------------------------------------ 4
    banner("4. T2 gradient-guided Bit-Flip Attack (tier A1: white-box)")
    rng = np.random.default_rng(123)
    idx = rng.choice(len(ytr), 512, replace=False)
    attacked = qm.clone()
    bfa_curve, fail_at = [], None

    def step(i, f, loss):
        nonlocal fail_at
        r = evaluate(attacked, test)
        bfa_curve.append({"k": i, "f1": r["f1"], "acc": r["acc"], "pnl": r["pnl"], **f})
        mark = ""
        if fail_at is None and r["f1"] <= fail_f1:
            fail_at, mark = i, "   <-- model has failed"
        print(f"flip {i:2d}: {f['layer']}[{f['index']:5d}] bit {f['bit']}  "
              f"{f['old']:+4d} -> {f['new']:+4d}   F1 {r['f1']:.3f}  acc {r['acc']*100:5.1f}%  "
              f"PnL {r['pnl']:+8.3f}{mark}", flush=True)

    bfa(attacked, xtr[idx], ytr[idx], n_bfa, on_step=step)
    after = evaluate(attacked, test)
    results["bfa"] = bfa_curve
    results["bfa_flips_to_failure"] = fail_at
    rand_fail = next((c["k"] for c in rand_curve if c["f1_mean"] <= fail_f1), None)
    results["random_flips_to_failure"] = rand_fail
    print(f"\nflips to failure:  BFA = {fail_at}   random = "
          f"{rand_fail if rand_fail else '> %d (never failed)' % ks[-1]}")
    print("after BFA   :", fmt(after))

    # ------------------------------------------------------------------ 5
    banner("5. Do the integrity checks see the BFA flips?")
    bad = attacked.to_bytes()
    c_hit, s_hit = crc.verify(bad), sip.verify(bad)
    print(f"CRC-32  flags {len(c_hit)} block(s): {c_hit}")
    print(f"SipHash flags {len(s_hit)} block(s): {s_hit}")
    results["detect_bfa"] = {"crc32": len(c_hit), "siphash": len(s_hit)}

    # ------------------------------------------------------------------ 6
    banner("6. T5 CRC-evading attack (tier A3: attacker knows the defense, not the key)")
    evasive = attacked.clone()
    inj = FaultInjector(evasive)
    by_block = {}
    off = qm.offsets()
    for f in [r for r in bfa_curve]:
        g = off[f["layer"]] + f["index"]
        by_block.setdefault(g // args.block, []).append((g % args.block, f["bit"]))
    n_comp = 0
    for blk, mal in sorted(by_block.items()):
        base = golden[blk * args.block:(blk + 1) * args.block]
        comp = crc_compensation(base, mal) or crc_compensation(base, mal, (0, 1, 2))
        for by, bi in comp:
            inj.flip_global(blk * args.block + by, bi, "T5-comp")
        n_comp += len(comp)
        print(f"block {blk:3d}: {len(mal)} malicious flip(s) + {len(comp)} compensating "
              f"low-order flips solved over GF(2)")
    ev_bytes = evasive.to_bytes()
    ev = evaluate(evasive, test)
    c2, s2 = crc.verify(ev_bytes), sip.verify(ev_bytes)
    overhead = (len(bfa_curve) + n_comp) / len(bfa_curve)
    print(f"\ntotal flips {len(bfa_curve) + n_comp} ({len(bfa_curve)} malicious + {n_comp} compensating)"
          f"  -> evasion overhead {overhead:.1f}x")
    print("evasive model:", fmt(ev))
    print(f"CRC-32  flags {len(c2)} block(s)   <-- {'EVADED' if not c2 else 'caught'}")
    print(f"SipHash flags {len(s2)} block(s)   <-- {'caught' if s2 else 'EVADED'}")
    results["t5"] = {"malicious": len(bfa_curve), "compensating": n_comp, "overhead": overhead,
                     "metrics": ev, "crc32_flags": len(c2), "siphash_flags": len(s2)}

    # ------------------------------------------------------------------ 7
    banner("7. Summary")
    rows = [("Clean INT8 model", clean, "-", "-"),
            (f"T2 BFA, {len(bfa_curve)} flips", after, "detects" if c_hit else "misses",
             "detects" if s_hit else "misses"),
            (f"T5 CRC-evading, {len(bfa_curve)+n_comp} flips", ev, "detects" if c2 else "MISSES",
             "detects" if s2 else "MISSES")]
    print(f"{'scenario':32s} {'acc':>6s} {'F1':>6s} {'PnL':>9s}   {'CRC-32':8s} {'SipHash':8s}")
    for name, m, a, b in rows:
        print(f"{name:32s} {m['acc']*100:5.1f}% {m['f1']:6.3f} {m['pnl']:+9.3f}   {a:8s} {b:8s}")
    with open(os.path.join(OUT, "results.json"), "w") as fh:
        json.dump(results, fh, indent=2)
    plot(results, fail_f1)
    print(f"\nsaved results/results.json and results/flips_vs_f1.png")


def plot(res, fail_f1):
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        return
    fig, ax = plt.subplots(figsize=(8, 4.5), dpi=150)
    r = res["random"]; b = res["bfa"]
    ax.plot([c["k"] for c in r], [c["f1_mean"] for c in r], "o-", color="#2F6FB0", label="T1 random flips (mean)")
    ax.plot([c["k"] for c in b], [c["f1"] for c in b], "s-", color="#C9741F", label="T2 gradient-guided BFA")
    ax.axhline(fail_f1, ls="--", color="#5A6472", lw=1)
    ax.text(1, fail_f1 + 0.01, "failure: no better than majority class", color="#5A6472", fontsize=9)
    ax.axhline(res["clean"]["f1"], ls=":", color="#0F1B2D", lw=1)
    ax.text(1, res["clean"]["f1"] + 0.01, "clean INT8 model", color="#0F1B2D", fontsize=9)
    ax.set_xscale("log"); ax.set_xlabel("number of bit flips (log scale)"); ax.set_ylabel("macro-F1 on test days 8-10")
    ax.set_title("FI-2010 INT8 MLP: random vs gradient-guided bit flips")
    ax.spines[["top", "right"]].set_visible(False); ax.legend(frameon=False)
    fig.tight_layout(); fig.savefig(os.path.join(OUT, "flips_vs_f1.png"))


if __name__ == "__main__":
    main()
