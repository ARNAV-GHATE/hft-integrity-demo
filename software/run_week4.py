"""Week 4: directional attack T3, stealthy directional attack T6, CRC-evading T5 across block
sizes. Experiment groups E4 (directional) and E5 (adaptive). Also exports the flip sets as
weight-memory images for the hardware attack-replay sequences.

    python run_week4.py            # ~1-2 min
    python run_week4.py --fast
"""
import argparse
import os

import numpy as np

from hft_demo.attacks_adv import (accuracy_on_others, crc_evade, directional_asr,
                                  directional_bfa, export_replay)
from hft_demo.attacks import random_flips
from hft_demo.common import ROOT, Ctx, banner, fmt
from hft_demo.defenses import WeightGuard, predictions
from hft_demo.model import CLASSES, evaluate
from run_week3 import make_d2, make_d7

import torch

UP, STAT, DOWN = 0, 1, 2
BLOCKS = [64, 128, 256, 512, 1024, 2048, 4096]


def detect_all(ctx, m, d2, d7, block=64):
    row = {"D2": d2.evaluate(m, ctx.test)["detected"]}
    for dn, mode in (("D3", "crc32"), ("D5", "siphash")):
        g = WeightGuard(mode, block); g.enroll(ctx.qm); row[dn] = bool(g.check(m))
    row["D7"] = d7.evaluate(predictions(m, ctx.test), ctx.test)["detected"]
    return row


def yn(v):
    return "detects" if v else "misses"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fast", action="store_true")
    args = ap.parse_args()
    n_flips = 10 if args.fast else 20
    ctx = Ctx()
    d2, d7 = make_d2(ctx), make_d7(ctx)
    res = {}
    rng = np.random.default_rng(42)
    batch = rng.choice(len(ctx.ytr), 4096, replace=False)
    xb, yb = ctx.xtr[batch], ctx.ytr[batch]

    # ------------------------------------------------------------------ E4: T3
    banner("1. E4: T3 directional attack  (attacker wants the model to BUY before a fall)")
    e4 = {}
    for src, tgt in ((DOWN, UP), (UP, DOWN)):
        name = f"{CLASSES[src]}->{CLASSES[tgt]}"
        asr0 = directional_asr(ctx.qm, ctx.test, src, tgt)
        m = ctx.qm.clone()
        curve = []

        def step(i, f, loss, m=m, curve=curve):
            curve.append({"k": i, "asr": directional_asr(m, ctx.test, src, tgt),
                          "acc_others": accuracy_on_others(m, ctx.test, src), **f})

        log = directional_bfa(m, xb, yb, src, tgt, n_flips, lam=1.0, on_step=step)
        met = evaluate(m, ctx.test)
        det = detect_all(ctx, m, d2, d7)
        e4[name] = {"asr_clean": asr0, "curve": curve, "final": met, "detect": det, "log": log}
        print(f"\n{name}: ASR {asr0*100:4.1f}% -> {curve[-1]['asr']*100:4.1f}% after {n_flips} flips; "
              f"accuracy on other inputs {accuracy_on_others(ctx.qm, ctx.test, src)*100:.1f}% -> "
              f"{curve[-1]['acc_others']*100:.1f}%")
        for c in curve[::max(1, n_flips // 5)]:
            print(f"   flip {c['k']:2d}: {c['layer']}[{c['index']:5d}] bit {c['bit']}  "
                  f"ASR {c['asr']*100:5.1f}%  acc-others {c['acc_others']*100:5.1f}%")
        print(f"   overall: {fmt(met)}")
        print("   " + "  ".join(f"{k} {yn(v)}" for k, v in det.items()))
    res["E4"] = {k: {kk: vv for kk, vv in v.items() if kk != "log"} for k, v in e4.items()}

    # ------------------------------------------------------------------ T6
    banner("2. T6 stealthy directional attack (also evades D2 bands and D7 signal mix)")
    with torch.no_grad():
        mix = torch.softmax(ctx.qm.forward(torch.from_numpy(xb)), 1).mean(0)
    m6 = ctx.qm.clone()
    log6 = directional_bfa(m6, xb, yb, DOWN, UP, n_flips, lam=1.0, tag="T6",
                           stealth={"d2": d2, "mix": mix, "mu": 5.0})
    met6 = evaluate(m6, ctx.test)
    det6 = detect_all(ctx, m6, d2, d7)
    asr6 = directional_asr(m6, ctx.test, DOWN, UP)
    print(f"down->up ASR {asr6*100:.1f}% (T3 reached {e4['down->up']['curve'][-1]['asr']*100:.1f}%)   {fmt(met6)}")
    print("   " + "  ".join(f"{k} {yn(v)}" for k, v in det6.items()))
    res["T6"] = {"asr": asr6, "final": met6, "detect": det6}

    # ------------------------------------------------------------------ E5: T5 sweep
    banner("3. E5: CRC-evading T5 against D3 across block sizes (T2 and T3 flip sets)")
    t2 = ctx.bfa_log(25)
    sets = {"T2 BFA": t2, "T3 down->up": e4["down->up"]["log"]}
    e5 = {}
    print(f"{'flip set':12s} {'block':>6s} {'blocks hit':>10s} {'comp flips':>10s} {'overhead':>9s} "
          f"{'F1':>6s}  {'D3':>7s} {'D5':>7s}")
    for sname, log in sets.items():
        e5[sname] = []
        for b in (BLOCKS[:4] if args.fast else BLOCKS):
            full, ncomp, stats = crc_evade(ctx.qm, ctx.golden, log, b)
            m = ctx.apply(full)
            met = evaluate(m, ctx.test)
            g3 = WeightGuard("crc32", b); g3.enroll(ctx.qm)
            g5 = WeightGuard("siphash", b); g5.enroll(ctx.qm)
            row = {"block": b, "blocks_hit": len(stats), "malicious": len(log), "compensating": ncomp,
                   "overhead": (len(log) + ncomp) / len(log), "f1": met["f1"],
                   "D3": bool(g3.check(m)), "D5": bool(g5.check(m))}
            e5[sname].append(row)
            print(f"{sname:12s} {b:6d} {len(stats):10d} {ncomp:10d} {row['overhead']:8.1f}x "
                  f"{met['f1']:6.3f}  {yn(row['D3']):>7s} {yn(row['D5']):>7s}")
    res["E5"] = e5

    # ------------------------------------------------------------------ export for hardware
    banner("4. Export flip sets for the hardware attack-replay sequences")
    m1 = ctx.qm.clone(); random_flips(m1, 20, np.random.default_rng(0))
    imgs = {"t1_random20": m1.to_bytes(),
            "t2_bfa": ctx.apply(t2).to_bytes(),
            "t3_down_up": ctx.apply(e4["down->up"]["log"]).to_bytes(),
            "t5_crc_b64": ctx.apply(crc_evade(ctx.qm, ctx.golden, t2, 64)[0]).to_bytes(),
            "t5_crc_b256": ctx.apply(crc_evade(ctx.qm, ctx.golden, t2, 256)[0]).to_bytes()}
    vec = os.path.join(os.path.dirname(ROOT), "hardware", "tb", "vectors")
    man = export_replay(vec, ctx.golden, imgs, block_sizes=(64, 256))
    for n, e in man["images"].items():
        print(f"{n:12s}: 64B blocks tampered {len(e['64']['tampered']):3d}, CRC flags "
              f"{len(e['64']['crc_flags']):3d}, SipHash flags {len(e['64']['sip_flags']):3d}")
    print(f"wrote {len(imgs)+1} images of {man['words']} 64-bit words + manifest.json to hardware/tb/vectors/")
    ctx.save("week4.json", res)
    print("\nsaved results/week4.json")


if __name__ == "__main__":
    main()
