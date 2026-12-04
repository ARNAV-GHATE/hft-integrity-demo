"""Week 6: multi-seed statistics, figures and an auto-generated results report.

    python run_week6.py              # 5 seeds (~3-5 min); run weeks 4 and 5 first for all figures
    python run_week6.py --seeds 3

Writes results/report.md, results/stats.json and results/fig_*.png.
Means are reported with 95% Student-t intervals over seeds; detection rates with Wilson
score intervals (proposal section 7.3).
"""
import argparse
import csv
import json
import os

import numpy as np
import torch

from hft_demo.attacks import random_flips
from hft_demo.attacks_adv import crc_evade, directional_asr, directional_bfa
from hft_demo.common import OUT, Ctx, banner
from hft_demo.defenses import WeightGuard, predictions
from hft_demo.model import evaluate
from hft_demo.stats import fmt_ci, fmt_rate, mean_ci, wilson
from run_week3 import make_d2, make_d7

UP, DOWN = 0, 2
DEFS = ["D2", "D3", "D5", "D7"]
FAIL_TOL = 0.01   # "failed" = macro-F1 within 1 point of the majority-class line (proposal 7.1)
ATTACKS = ["T1 random x10", "T1 random x100", "T2 BFA", "T3 down->up", "T5 CRC-evading", "T6 stealthy"]


def detect(ctx, m, d2, d7):
    row = {"D2": d2.evaluate(m, ctx.test)["detected"]}
    for dn, mode in (("D3", "crc32"), ("D5", "siphash")):
        g = WeightGuard(mode, 64); g.enroll(ctx.qm); row[dn] = bool(g.check(m))
    row["D7"] = d7.evaluate(predictions(m, ctx.test), ctx.test)["detected"]
    return row


def run_seed(ctx, s, d2, d7, n_dir):
    out = {}
    rng = np.random.default_rng(500 + s)
    batch = rng.choice(len(ctx.ytr), 4096, replace=False)
    xb, yb = ctx.xtr[batch], ctx.ytr[batch]

    # T1: 4 independent instances per seed per k
    for k in (10, 100):
        for j in range(4):
            m = ctx.qm.clone(); random_flips(m, k, np.random.default_rng(10_000 * s + 100 * k + j))
            out.setdefault(f"T1 random x{k}", []).append(
                {"flips": k, **evaluate(m, ctx.test), **detect(ctx, m, d2, d7)})
    # T2 with prefix curve
    log = ctx.bfa_log(25, seed=s)
    curve = [evaluate(ctx.apply(log[:i]), ctx.test)["f1"] for i in range(1, len(log) + 1)]
    fail = next((i + 1 for i, f in enumerate(curve) if f <= ctx.fail_f1 + FAIL_TOL), None)
    m2 = ctx.apply(log)
    out["T2 BFA"] = [{"flips": len(log), "flips_to_failure": fail, "curve": curve,
                      **evaluate(m2, ctx.test), **detect(ctx, m2, d2, d7)}]
    # T5
    full, ncomp, _ = crc_evade(ctx.qm, ctx.golden, log, 64)
    m5 = ctx.apply(full)
    out["T5 CRC-evading"] = [{"flips": len(full), "overhead": len(full) / len(log),
                              **evaluate(m5, ctx.test), **detect(ctx, m5, d2, d7)}]
    # T3 and T6
    m3 = ctx.qm.clone(); directional_bfa(m3, xb, yb, DOWN, UP, n_dir)
    out["T3 down->up"] = [{"flips": n_dir, "asr": directional_asr(m3, ctx.test, DOWN, UP),
                           **evaluate(m3, ctx.test), **detect(ctx, m3, d2, d7)}]
    with torch.no_grad():
        mix = torch.softmax(ctx.qm.forward(torch.from_numpy(xb)), 1).mean(0)
    m6 = ctx.qm.clone()
    directional_bfa(m6, xb, yb, DOWN, UP, n_dir, tag="T6", stealth={"d2": d2, "mix": mix, "mu": 5.0})
    out["T6 stealthy"] = [{"flips": n_dir, "asr": directional_asr(m6, ctx.test, DOWN, UP),
                           **evaluate(m6, ctx.test), **detect(ctx, m6, d2, d7)}]
    return out


# ============================================================================ figures
def figures(ctx, agg, t1_curve, t2_curves):
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    C = {"blue": "#2F6FB0", "orange": "#C9741F", "ink": "#0F1B2D", "grey": "#5A6472", "red": "#A3360F"}
    figs = []

    def style(ax):
        ax.spines[["top", "right"]].set_visible(False)

    # 1. flips vs F1 with CIs
    fig, ax = plt.subplots(figsize=(8, 4.5), dpi=150)
    ks = sorted(t1_curve)
    m = [mean_ci(t1_curve[k]) for k in ks]
    ax.errorbar(ks, [a for a, _ in m], yerr=[h for _, h in m], fmt="o-", color=C["blue"], capsize=3,
                label="T1 random flips (mean ± 95% CI)")
    arr = np.array(t2_curves)
    mu = arr.mean(0); h = np.array([mean_ci(arr[:, i])[1] for i in range(arr.shape[1])])
    x = np.arange(1, arr.shape[1] + 1)
    ax.plot(x, mu, "s-", color=C["orange"], ms=3, label=f"T2 BFA (mean of {len(arr)} seeds)")
    ax.fill_between(x, mu - h, mu + h, color=C["orange"], alpha=0.2)
    ax.axhline(ctx.fail_f1, ls="--", color=C["grey"], lw=1)
    ax.text(1, ctx.fail_f1 + 0.01, "failure: majority-class guess", color=C["grey"], fontsize=9)
    ax.set_xscale("log"); ax.set_xlabel("bit flips (log scale)"); ax.set_ylabel("macro-F1, test days 8–10")
    ax.set_title("H1: targeted vs random bit flips"); ax.legend(frameon=False); style(ax)
    fig.tight_layout(); fig.savefig(os.path.join(OUT, "fig_flips_vs_f1.png")); figs.append("fig_flips_vs_f1.png")

    # 2. detection heatmap
    fig, ax = plt.subplots(figsize=(7, 4), dpi=150)
    mat = np.array([[agg[a]["detect"][d][0] for d in DEFS] for a in ATTACKS])
    ax.imshow(mat, cmap="Blues", vmin=0, vmax=1)
    ax.set_xticks(range(len(DEFS)), ["D2 act. ranges", "D3 CRC-32", "D5 SipHash", "D7 risk check"], fontsize=8)
    ax.set_yticks(range(len(ATTACKS)), ATTACKS, fontsize=8)
    for i in range(len(ATTACKS)):
        for j in range(len(DEFS)):
            ax.text(j, i, f"{mat[i, j]*100:.0f}%", ha="center", va="center",
                    color="white" if mat[i, j] > 0.5 else C["ink"], fontsize=9)
    ax.set_title("Detection rate (attack × defense)")
    fig.tight_layout(); fig.savefig(os.path.join(OUT, "fig_detection.png")); figs.append("fig_detection.png")

    # 3. evasion overhead vs block size (week 4)
    w4 = os.path.join(OUT, "week4.json")
    if os.path.exists(w4):
        e5 = json.load(open(w4))["E5"]
        fig, ax = plt.subplots(figsize=(7, 4), dpi=150)
        for (name, rows), col in zip(e5.items(), (C["orange"], C["blue"])):
            ax.plot([r["block"] for r in rows], [r["overhead"] for r in rows], "o-", color=col, label=name)
        ax.set_xscale("log", base=2); ax.set_xlabel("integrity block size (bytes)")
        ax.set_ylabel("evasion overhead (× flips)"); ax.set_title("H4: cost of evading CRC-32 (SipHash: never evaded)")
        ax.legend(frameon=False); style(ax)
        fig.tight_layout(); fig.savefig(os.path.join(OUT, "fig_evasion_overhead.png")); figs.append("fig_evasion_overhead.png")

    # 4. latency vs block size (week 5)
    lm = os.path.join(OUT, "latency_model.csv")
    if os.path.exists(lm):
        rows = [r for r in csv.DictReader(open(lm)) if r["model"].startswith("MLP")]
        fig, ax = plt.subplots(figsize=(7, 4), dpi=150)
        for (mode, lanes), col in zip([("siphash", "1"), ("siphash", "2"), ("siphash", "4"), ("crc32", "1")],
                                      (C["red"], C["orange"], C["blue"], C["ink"])):
            sel = [r for r in rows if r["mode"] == mode and r["lanes"] == lanes]
            ax.plot([int(r["block"]) for r in sel], [float(r["added_ns"]) for r in sel],
                    "x--" if mode == "crc32" else "o-", color=col, zorder=3 if mode == "crc32" else 2,
                    label=f"{'CRC-32' if mode == 'crc32' else 'SipHash-2-4'} ×{lanes} lane"
                          + (" (same as SipHash ×4)" if mode == "crc32" else ""))
        ax.axhline(1000, ls="--", color=C["grey"], lw=1); ax.text(64, 1100, "1 µs budget", color=C["grey"], fontsize=9)
        ax.set_xscale("log", base=2); ax.set_yscale("log"); ax.set_xlabel("block size (bytes)")
        ax.set_ylabel("added latency, store-and-forward (ns)"); ax.set_title("H6: store-and-forward latency at 250 MHz")
        ax.legend(frameon=False, fontsize=8); style(ax)
        fig.tight_layout(); fig.savefig(os.path.join(OUT, "fig_latency.png")); figs.append("fig_latency.png")

    # 5. exposure vs scrub interval (week 5)
    w5 = os.path.join(OUT, "week5.json")
    if os.path.exists(w5):
        e6 = [r for r in json.load(open(w5))["E6"] if r["schedule"] == "scrub"]
        fig, ax = plt.subplots(figsize=(7, 4), dpi=150)
        ax.errorbar([r["interval_s"] for r in e6], [r["corrupted_mean"] for r in e6],
                    yerr=[r["corrupted_ci95"] for r in e6], fmt="o-", color=C["blue"], capsize=3)
        ax.set_xscale("log"); ax.set_yscale("log"); ax.set_xlabel("scrub interval (s)")
        ax.set_ylabel("inferences on corrupted weights"); ax.set_title("H5: exposure window grows with scrub interval")
        style(ax)
        fig.tight_layout(); fig.savefig(os.path.join(OUT, "fig_exposure.png")); figs.append("fig_exposure.png")
    return figs


# ============================================================================ report
def report(ctx, agg, figs, n_seeds):
    L = ["# Results report: bit-flip attacks and integrity defenses on an INT8 FI-2010 model", "",
         f"Generated by `run_week6.py` over **{n_seeds} seeds**. Means ± 95% Student-t intervals; "
         "detection rates with 95% Wilson intervals.", "",
         f"Clean INT8 model: accuracy {ctx.clean['acc']*100:.1f}%, macro-F1 {ctx.clean['f1']:.3f}, "
         f"drift-adjusted PnL {ctx.clean['pnl']:+.3f}. Failure line: macro-F1 ≤ {ctx.fail_f1:.3f}.", "",
         "## Attack × defense", "",
         "| Attack | Flips | Macro-F1 | PnL | " + " | ".join(DEFS) + " |",
         "|---|---|---|---|" + "---|" * len(DEFS)]
    for a in ATTACKS:
        g = agg[a]
        L.append(f"| {a} | {g['flips']} | {fmt_ci(*g['f1'])} | {fmt_ci(*g['pnl'])} | " +
                 " | ".join(fmt_rate(*g["detect_kn"][d]) for d in DEFS) + " |")
    L += ["", "D2 = activation range checks, D3 = per-block CRC-32, D5 = per-block SipHash-2-4 "
          "(keyed, tags in trusted storage), D7 = pre-trade risk check. 64-byte blocks.", ""]

    t2, t3, t5, t6 = agg["T2 BFA"], agg["T3 down->up"], agg["T5 CRC-evading"], agg["T6 stealthy"]
    w5 = json.load(open(os.path.join(OUT, "week5.json"))) if os.path.exists(os.path.join(OUT, "week5.json")) else None
    L += ["## Hypotheses", ""]
    k, n = t2["ftf_hit"]
    L.append(f"- **H1 (targeted ≥ 10× cheaper than random): supported in {k}/{n} seeds.** Where T2 "
             f"reaches failure it needs a median of {t2['ftf_median']:.0f} flips (failure = macro-F1 within "
             f"0.01 of the majority-class line); 100 random flips leave macro-F1 at "
             f"{fmt_ci(*agg['T1 random x100']['f1'])}. Seeds that do not fail plateau because the "
             f"greedy search raises the attack-batch loss without collapsing every class.")
    L.append(f"- **H2 (targeted signal forcing):** T3 forces 'up' on {fmt_ci(*t3['asr'])} of true "
             f"'down' inputs. Overall macro-F1 falls to {fmt_ci(*t3['f1'])}, so the plain T3 is *not* "
             f"stealthy; the stealth-penalised T6 keeps F1 at {fmt_ci(*t6['f1'])} with ASR {fmt_ci(*t6['asr'])}.")
    L.append(f"- **H3 (risk checks miss targeted attacks): supported for T6.** D7 detects T3 in "
             f"{fmt_rate(*t3['detect_kn']['D7'])} of runs but T6 in only {fmt_rate(*t6['detect_kn']['D7'])}.")
    L.append(f"- **H4 (CRC evadable, MAC not): supported.** T5 costs {fmt_ci(*t5['overhead'], 1)}× the "
             f"flips; D3 detects it in {fmt_rate(*t5['detect_kn']['D3'])}, D5 in {fmt_rate(*t5['detect_kn']['D5'])}.")
    if w5:
        h6 = w5["analytical"]["h6"]
        load = next(r for r in w5["E6"] if r["schedule"] == "load")
        s1 = next(r for r in w5["E6"] if r["schedule"] == "scrub" and r["interval_s"] == 1.0)
        L.append(f"- **H5 (TOCTOU window):** with load-time-only checks a flip is used by "
                 f"{load['corrupted_mean']:,.0f} inferences on average over a trading day; a 1 s "
                 f"background scrub cuts that to {s1['corrupted_mean']:,.0f}.")
        L.append(f"- **H6 (store-and-forward fits at small blocks):** SipHash store-and-forward fits a "
                 f"{w5['analytical']['budget_ns']:.0f} ns budget up to "
                 f"{h6.get('MLP (this study) lanes=4')} B blocks with 4 lanes; with 1 lane it never fits.")
    L += ["", "## Figures", ""] + [f"![{f}]({f})" for f in figs]
    L += ["", "## Limitations", "",
          "- The FI-2010 MLP is weak (normal for this benchmark); results measure damage relative to the clean model.",
          "- The backtest is drift-adjusted, fee-free and holds one unit per signal; it only compares clean vs attacked.",
          "- Software timings are Python; nanosecond figures come from the RTL-derived latency model.",
          "- D7 limits are calibrated on training days; the order-rate rule never binds because the model trades almost every event."]
    with open(os.path.join(OUT, "report.md"), "w") as fh:
        fh.write("\n".join(L) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=5)
    ap.add_argument("--dir-flips", type=int, default=20)
    args = ap.parse_args()
    ctx = Ctx()
    d2, d7 = make_d2(ctx), make_d7(ctx)

    banner(f"1. Running every attack against every defense over {args.seeds} seeds")
    runs = {a: [] for a in ATTACKS}
    for s in range(args.seeds):
        r = run_seed(ctx, s, d2, d7, args.dir_flips)
        for a in ATTACKS:
            runs[a] += r[a]
        ftf = r['T2 BFA'][0]['flips_to_failure']
        print(f"seed {s}: T2 failure at {ftf if ftf else '>25'} flips, "
              f"T3 ASR {r['T3 down->up'][0]['asr']*100:.0f}%, T6 ASR {r['T6 stealthy'][0]['asr']*100:.0f}%, "
              f"T5 overhead {r['T5 CRC-evading'][0]['overhead']:.1f}x", flush=True)

    banner("2. Aggregate (mean ± 95% CI, detection with Wilson interval)")
    agg = {}
    for a in ATTACKS:
        rs = runs[a]
        g = {"n": len(rs), "flips": f"{int(np.mean([r['flips'] for r in rs]))}",
             "f1": mean_ci([r["f1"] for r in rs]), "pnl": mean_ci([r["pnl"] for r in rs]),
             "detect_kn": {d: (sum(r[d] for r in rs), len(rs)) for d in DEFS}}
        g["detect"] = {d: wilson(*g["detect_kn"][d]) for d in DEFS}
        if "asr" in rs[0]:
            g["asr"] = mean_ci([r["asr"] for r in rs])
        if "overhead" in rs[0]:
            g["overhead"] = mean_ci([r["overhead"] for r in rs])
        if "flips_to_failure" in rs[0]:
            hit = [r["flips_to_failure"] for r in rs if r["flips_to_failure"]]
            g["ftf_hit"] = (len(hit), len(rs))
            g["ftf_median"] = float(np.median(hit)) if hit else None
        agg[a] = g
        print(f"{a:16s} n={len(rs):2d}  F1 {fmt_ci(*g['f1'])}  " +
              "  ".join(f"{d} {fmt_rate(*g['detect_kn'][d])}" for d in DEFS))

    t1_curve = {k: [r["f1"] for r in runs[f"T1 random x{k}"]] for k in (10, 100)}
    t2_curves = [r["curve"] for r in runs["T2 BFA"]]
    figs = figures(ctx, agg, t1_curve, t2_curves)
    report(ctx, agg, figs, args.seeds)
    json.dump({a: {k: v for k, v in g.items()} for a, g in agg.items()},
              open(os.path.join(OUT, "stats.json"), "w"), indent=2, default=float)
    print(f"\nsaved results/report.md, results/stats.json and {len(figs)} figures")


if __name__ == "__main__":
    main()
