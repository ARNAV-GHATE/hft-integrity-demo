"""Week 3: defenses D2, D3, D5, D7, recovery options, and experiment group E1 (baseline).

    python run_week3.py

E1 = no attack x every defense: false alarms, PnL kept, memory and time overhead.
Then a first look at which defense catches which attack, and what each recovery option buys.
"""
import numpy as np

from hft_demo.attacks import FaultInjector, crc_compensation, random_flips
from hft_demo.common import Ctx, banner, fmt
from hft_demo.defenses import (ActivationRangeCheck, PreTradeRiskCheck, WeightGuard,
                               load_train_mid, pnl_from_preds, predictions)
from hft_demo.common import DATA
from hft_demo.model import evaluate

BLOCKS = [64, 256, 1024, 4096]


def make_d2(ctx, margin=0.10):
    """D2 calibrated on two disjoint clean training splits (bands, then alarm threshold)."""
    perm = np.random.default_rng(7).permutation(len(ctx.ytr))
    return ActivationRangeCheck(margin=margin, window=1000).calibrate(
        ctx.qm, ctx.xtr[np.sort(perm[:40000])], ctx.xtr[np.sort(perm[40000:120000])])


def make_d7(ctx):
    mid_tr = load_train_mid(DATA)
    pred_tr = predictions(ctx.qm, [(ctx.xtr, ctx.ytr, mid_tr)])[0]
    return PreTradeRiskCheck().calibrate(pred_tr, mid_tr)


def t5_from(ctx, log, block):
    """Build the CRC-evading version of a flip log for a given block size."""
    by_block, off = {}, ctx.qm.offsets()
    for f in log:
        g = off[f["layer"]] + f["index"]
        by_block.setdefault(g // block, []).append((g % block, f["bit"]))
    comp_log = []
    for blk, mal in by_block.items():
        base = ctx.golden[blk * block:(blk + 1) * block]
        comp = crc_compensation(base, mal) or crc_compensation(base, mal, (0, 1, 2))
        for by, bi in comp:
            layer, idx = ctx.qm.locate(blk * block + by)
            comp_log.append({"layer": layer, "index": idx, "bit": bi, "tag": "T5-comp"})
    return log + comp_log


def main():
    ctx = Ctx()
    res = {}

    # ------------------------------------------------------------------ calibration
    banner("1. Calibrate D2 and D7 on clean TRAINING data (never on the test days)")
    d2 = make_d2(ctx)
    print(f"D2: per-neuron bands on 40,000 training samples, margin 10%; "
          f"alarm = >= {d2.k_alarm} flagged inferences in any window of {d2.window}")
    d7 = make_d7(ctx)
    print(f"D7: position limit {d7.pos_limit:.0f} units, order-rate {d7.rate_limit:.0f} "
          f"per {d7.rate_window} events, drawdown kill switch {d7.dd_limit:.3f}")

    # ------------------------------------------------------------------ E1
    banner("2. E1 baseline: clean model under every defense (false alarms and cost)")
    e1 = {}
    r2 = d2.evaluate(ctx.qm, ctx.test)
    e1["D2"] = {"false_alarm_days": sum(a is not None for a in r2["alarm_at"]),
                "flag_rate": r2["flag_rate"]}
    print(f"D2 activation ranges : per-inference flag rate {r2['flag_rate']*100:.3f}%   "
          f"alarms on {e1['D2']['false_alarm_days']}/3 test days")
    preds = predictions(ctx.qm, ctx.test)
    r7 = d7.evaluate(preds, ctx.test)
    e1["D7"] = {"false_halt_days": sum(h is not None for h in r7["halt_at"]),
                "pnl_with_halt": r7["pnl_with_halt"], "rules": r7["rules"]}
    print(f"D7 pre-trade risk    : halts on {e1['D7']['false_halt_days']}/3 test days   "
          f"PnL kept {r7['pnl_with_halt']:+.3f} of {ctx.clean['pnl']:+.3f}")
    print(f"\n{'block':>6s} | {'D3 CRC-32':^28s} | {'D5 SipHash-2-4':^28s}")
    print(f"{'bytes':>6s} | {'false alarms  tag mem  check ms':^28s} | {'false alarms  tag mem  check ms':^28s}")
    for b in BLOCKS:
        row = {}
        for name, mode in (("D3", "crc32"), ("D5", "siphash")):
            g = WeightGuard(mode, b); g.enroll(ctx.qm)
            row[name] = {"false_alarms": len(g.check(ctx.qm)), "mem_overhead": g.memory_overhead(),
                         "check_ms": g.time_full_check(ctx.qm) * 1e3}
        e1[f"block_{b}"] = row
        print(f"{b:6d} | {row['D3']['false_alarms']:12d}  {row['D3']['mem_overhead']*100:6.2f}%  "
              f"{row['D3']['check_ms']:8.2f} | {row['D5']['false_alarms']:12d}  "
              f"{row['D5']['mem_overhead']*100:6.2f}%  {row['D5']['check_ms']:8.2f}")
    print("(check ms = pure-Python time to verify all weights once; hardware cost is Week 5)")
    res["E1"] = e1

    # ------------------------------------------------------------------ detection preview
    banner("3. Which defense catches which attack? (64-byte blocks)")
    t2 = ctx.bfa_log(25)
    attacks = {"T1 random x100": None, "T2 BFA x25": t2, "T5 CRC-evading": t5_from(ctx, t2, 64)}
    det = {}
    print(f"{'attack':18s} {'flips':>5s}  {'F1':>5s}  {'D2':>8s} {'D3':>8s} {'D5':>8s} {'D7':>8s}")
    for name, log in attacks.items():
        if log is None:
            m = ctx.qm.clone(); random_flips(m, 100, np.random.default_rng(0)); nflips = 100
        else:
            m = ctx.apply(log); nflips = len(log)
        met = evaluate(m, ctx.test)
        row = {"D2": d2.evaluate(m, ctx.test)["detected"]}
        for dn, mode in (("D3", "crc32"), ("D5", "siphash")):
            g = WeightGuard(mode, 64); g.enroll(ctx.qm); row[dn] = bool(g.check(m))
        row["D7"] = d7.evaluate(predictions(m, ctx.test), ctx.test)["detected"]
        det[name] = {"flips": nflips, "f1": met["f1"], **row}
        yn = lambda v: "detects" if v else "misses"
        print(f"{name:18s} {nflips:5d}  {met['f1']:.3f}  " + " ".join(f"{yn(row[k]):>8s}" for k in ("D2", "D3", "D5", "D7")))
    res["detection_preview"] = det

    # ------------------------------------------------------------------ recovery
    banner("4. Recovery after T2 is detected by D5 (inline check before the first inference)")
    rec = {}
    for how in ("reload", "zero", "halt"):
        m = ctx.apply(t2)
        g = WeightGuard("siphash", 64, recovery=how); g.enroll(ctx.qm)
        bad = g.check(m)
        halted = g.recover(m, bad)
        met = evaluate(m, ctx.test)
        pnl = 0.0 if halted else met["pnl"]
        rec[how] = {"blocks": len(bad), "acc": met["acc"], "f1": met["f1"], "pnl": pnl,
                    "out_of_market": halted}
        note = "trading halted, PnL 0 until an operator reloads" if halted else fmt(met)
        print(f"{how:7s}: {len(bad)} bad block(s) -> {note}")
    print(f"clean  : {fmt(ctx.clean)}")
    res["recovery"] = rec
    ctx.save("week3.json", res)
    print("\nsaved results/week3.json")


if __name__ == "__main__":
    main()
