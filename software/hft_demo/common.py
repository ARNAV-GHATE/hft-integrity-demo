"""Shared setup for the weekly experiment scripts: data, model, cached attacks, printing."""
import json
import os
import time

import numpy as np
import torch

from .attacks import FaultInjector, bfa
from .model import MLP, QuantMLP, evaluate, load_fi2010, majority_f1, train_mlp

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "data")
OUT = os.path.join(ROOT, "results")


def banner(title):
    print("\n" + "=" * 76 + f"\n  {title}\n" + "=" * 76, flush=True)


def fmt(m):
    return (f"acc {m['acc']*100:5.1f}%  F1 {m['f1']:.3f}  PnL {m['pnl']:+8.3f}")


class Ctx:
    """Everything an experiment needs. Built once per script."""

    def __init__(self, quiet=False):
        torch.set_num_threads(max(1, os.cpu_count() or 1))
        os.makedirs(OUT, exist_ok=True)
        t0 = time.time()
        (self.xtr, self.ytr), self.test = load_fi2010(DATA)
        ckpt = os.path.join(OUT, "mlp_fp32.pt")
        fm = MLP()
        if os.path.exists(ckpt):
            fm.load_state_dict(torch.load(ckpt)); fm.eval()
        else:
            fm = train_mlp(self.xtr, self.ytr); torch.save(fm.state_dict(), ckpt)
        self.qm = QuantMLP(fm)
        self.golden = self.qm.to_bytes()
        self.clean = evaluate(self.qm, self.test)
        self.fail_f1, _ = majority_f1(self.test)
        rng = np.random.default_rng(123)
        self.atk_idx = rng.choice(len(self.ytr), 512, replace=False)
        if not quiet:
            print(f"data + model ready in {time.time()-t0:.1f}s   clean INT8: {fmt(self.clean)}"
                  f"   failure line F1 <= {self.fail_f1:.3f}")

    # ------------------------------------------------------------------ cached attacks
    def bfa_log(self, n_flips=25, seed=None):
        """T2 flip list. Seed None = the canonical attack batch (cached on disk)."""
        idx = self.atk_idx if seed is None else \
            np.random.default_rng(1000 + seed).choice(len(self.ytr), 512, replace=False)
        path = os.path.join(OUT, f"t2_log_{n_flips}_{'base' if seed is None else seed}.json")
        if os.path.exists(path):
            return json.load(open(path))
        m = self.qm.clone()
        log = bfa(m, self.xtr[idx], self.ytr[idx], n_flips)
        json.dump(log, open(path, "w"))
        return log

    def apply(self, log, base=None):
        """Replay a fault log onto a fresh copy of the clean model (or `base`)."""
        m = (base or self.qm).clone()
        inj = FaultInjector(m)
        for f in log:
            inj.flip(f["layer"], f["index"], f["bit"], f.get("tag", ""))
        return m

    def save(self, name, obj):
        with open(os.path.join(OUT, name), "w") as fh:
            json.dump(obj, fh, indent=2, default=float)
