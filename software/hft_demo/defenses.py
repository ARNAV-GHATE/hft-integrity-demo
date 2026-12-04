"""Week 3 defenses and recovery.

D2  ActivationRangeCheck  - per-neuron activation bounds calibrated on clean data
D3  WeightGuard('crc32')  - per-block CRC-32, tags in trusted storage
D5  WeightGuard('siphash')- per-block SipHash-2-4 keyed MAC, key + tags in trusted storage
D7  PreTradeRiskCheck     - 15c3-5 style output controls: position limit, order-rate limit,
                            drawdown kill switch. Calibrated on the clean model.

Recovery on detection (for D3/D5): 'reload' the block from the golden copy,
'zero' the block (RADAR-style), or 'halt' trading.
"""
import os
import time

import numpy as np
import torch
import torch.nn.functional as F

from .integrity import BlockVerifier
from .model import HORIZON, forward_return


# ============================================================================ helpers
@torch.no_grad()
def forward_trace(qm, x):
    """Same computation as QuantMLP.forward, but returns every layer's activations."""
    ws = qm.weights()
    h1 = F.relu(F.linear(x, ws["fc1"], qm.bias["fc1"]))
    h2 = F.relu(F.linear(h1, ws["fc2"], qm.bias["fc2"]))
    lo = F.linear(h2, ws["fc3"], qm.bias["fc3"])
    return {"fc1": h1, "fc2": h2, "fc3": lo}


def write_bytes(qm, offset, data: bytes):
    """Overwrite the int8 weight memory at a global byte offset (used by recovery)."""
    for i, b in enumerate(data):
        layer, idx = qm.locate(offset + i)
        qm.q[layer].view(-1).view(torch.uint8)[idx] = b


def predictions(qm, test):
    with torch.no_grad():
        return [qm.forward(torch.from_numpy(x)).argmax(1).numpy() for x, _, _ in test]


def pnl_from_preds(preds, test, halted_from=None):
    """Backtest PnL; if halted_from[d] is set, positions are flat from that index on day d."""
    total = 0.0
    for d, (p, (_, _, mid)) in enumerate(zip(preds, test)):
        pos = np.where(p == 0, 1.0, np.where(p == 2, -1.0, 0.0))
        if halted_from is not None and halted_from[d] is not None:
            pos[halted_from[d]:] = 0.0
        total += float((pos * forward_return(mid)).sum())
    return total


def load_train_mid(data_dir):
    a = np.load(os.path.join(data_dir, "Train_Dst_NoAuction_DecPre_CF_7.npy"))
    return (a[0] + a[2]) / 2.0


# ============================================================================ D2
class ActivationRangeCheck:
    """D2: flag an inference if any activation leaves its calibrated [lo, hi] band.

    The band for each neuron is the clean min/max over calibration data, widened by
    `margin` x (hi - lo). A single flag is noisy, so the alarm fires only when at least
    `k_alarm` inferences in a sliding window of `window` are flagged. k_alarm is calibrated
    so the clean model never alarms on the calibration stream.
    """

    def __init__(self, margin=0.10, window=1000):
        self.margin, self.window = margin, window
        self.lo = self.hi = None
        self.k_alarm = 1

    def calibrate(self, qm, x_band, x_alarm):
        """Bands from x_band; alarm threshold from a *different* clean split x_alarm,
        so the threshold reflects how often unseen clean data leaves the bands."""
        acts = forward_trace(qm, torch.from_numpy(x_band))
        self.lo, self.hi = {}, {}
        for n, a in acts.items():
            lo, hi = a.min(0).values, a.max(0).values
            w = (hi - lo).clamp_min(1e-6) * self.margin
            self.lo[n], self.hi[n] = lo - w, hi + w
        clean_flags = self.flags(qm, x_alarm)
        self.k_alarm = 2 * int(self._max_window_count(clean_flags)) + 1   # 2x safety factor
        return self

    def flags(self, qm, x):
        acts = forward_trace(qm, torch.from_numpy(x))
        bad = torch.zeros(len(x), dtype=torch.bool)
        for n, a in acts.items():
            bad |= ((a < self.lo[n]) | (a > self.hi[n])).any(1)
        return bad.numpy()

    def _max_window_count(self, f):
        if len(f) == 0:
            return 0
        c = np.convolve(f.astype(np.int32), np.ones(self.window, dtype=np.int32), "valid") \
            if len(f) >= self.window else np.array([f.sum()])
        return c.max()

    def first_alarm(self, f):
        """Index of the first inference at which the windowed alarm fires (or None)."""
        if len(f) < self.window:
            return None if f.sum() < self.k_alarm else len(f) - 1
        c = np.convolve(f.astype(np.int32), np.ones(self.window, dtype=np.int32), "valid")
        hit = np.where(c >= self.k_alarm)[0]
        return None if len(hit) == 0 else int(hit[0] + self.window - 1)

    def evaluate(self, qm, test):
        """Per-inference flag rate and the first alarm index on each test day."""
        rates, alarms = [], []
        for x, _, _ in test:
            f = self.flags(qm, x)
            rates.append(f.mean())
            alarms.append(self.first_alarm(f))
        return {"flag_rate": float(np.mean(rates)), "alarm_at": alarms,
                "detected": any(a is not None for a in alarms)}


# ============================================================================ D3 / D5
class WeightGuard:
    """D3 (crc32) or D5 (siphash): per-block tags over the int8 weight memory.

    schedule is recorded for the latency/exposure model (Week 5); functionally a check
    is a call to `check()`, and `recover()` applies the chosen recovery action.
    """

    def __init__(self, mode, block_size=64, key=None, schedule="inline", recovery="reload"):
        assert mode in ("crc32", "siphash")
        assert schedule in ("inline", "load", "scrub")
        assert recovery in ("reload", "zero", "halt")
        if mode == "siphash" and key is None:
            key = os.urandom(16)
        self.v = BlockVerifier(mode, block_size, key)
        self.mode, self.block_size = mode, block_size
        self.schedule, self.recovery = schedule, recovery
        self.golden = None

    @property
    def tag_bytes(self):
        return 4 if self.mode == "crc32" else 8

    def enroll(self, qm):
        self.golden = qm.to_bytes()
        self.v.enroll(self.golden)

    def check(self, qm):
        return self.v.verify(qm.to_bytes())

    def recover(self, qm, bad_blocks):
        """Returns True if trading must halt."""
        if self.recovery == "halt":
            return bool(bad_blocks)
        for b in bad_blocks:
            off = b * self.block_size
            n = min(self.block_size, len(self.golden) - off)
            data = self.golden[off:off + n] if self.recovery == "reload" else bytes(n)
            write_bytes(qm, off, data)
        return False

    def memory_overhead(self):
        n_blocks = len(self.v.ref_tags)
        return n_blocks * self.tag_bytes / len(self.golden)

    def time_full_check(self, qm, repeats=5):
        """Median wall time (s) to verify the whole weight memory once (software, Python)."""
        self.check(qm)                               # warm-up
        ts = []
        for _ in range(repeats):
            t = time.perf_counter(); self.check(qm); ts.append(time.perf_counter() - t)
        return float(np.median(ts))


# ============================================================================ D7
class PreTradeRiskCheck:
    """D7: output-level controls in the style of SEC Rule 15c3-5.

    Each prediction is an order for one unit held for HORIZON events (up = buy, down = sell).
      * position limit : |net open position| <= pos_limit
      * order-rate     : orders in any `rate_window` events <= rate_limit
      * kill switch    : running drawdown of the marked-to-market PnL <= dd_limit
    Limits are set from the clean model's behaviour on calibration data, widened by `slack`.
    The first breach halts trading for the rest of the day.
    """

    def __init__(self, rate_window=500, slack=1.10):
        self.rate_window, self.slack = rate_window, slack
        self.pos_limit = self.rate_limit = self.dd_limit = None

    @staticmethod
    def _series(pred, mid, rate_window):
        pos = np.where(pred == 0, 1.0, np.where(pred == 2, -1.0, 0.0))
        k = np.ones(HORIZON)
        net = np.convolve(pos, k)[:len(pos)]                     # open position at each step
        orders = (pos != 0).astype(np.int32)
        rate = np.convolve(orders, np.ones(rate_window, dtype=np.int32))[:len(pos)]
        pnl = np.cumsum(pos * forward_return(mid))
        dd = np.maximum.accumulate(pnl) - pnl
        return np.abs(net), rate, dd

    def calibrate(self, pred_cal, mid_cal):
        a, r, d = self._series(pred_cal, mid_cal, self.rate_window)
        self.pos_limit = float(a.max() * self.slack)
        self.rate_limit = float(r.max() * self.slack)
        self.dd_limit = float(d.max() * self.slack)
        return self

    def breach(self, pred, mid):
        """(index of first breach or None, which rule)."""
        a, r, d = self._series(pred, mid, self.rate_window)
        firsts = []
        for name, s, lim in (("position", a, self.pos_limit), ("order-rate", r, self.rate_limit),
                             ("drawdown", d, self.dd_limit)):
            hit = np.where(s > lim)[0]
            if len(hit):
                firsts.append((int(hit[0]), name))
        return min(firsts) if firsts else (None, None)

    def evaluate(self, preds, test):
        halts, rules = [], []
        for p, (_, _, mid) in zip(preds, test):
            i, rule = self.breach(p, mid)
            halts.append(i); rules.append(rule)
        return {"halt_at": halts, "rules": rules, "detected": any(h is not None for h in halts),
                "pnl_with_halt": pnl_from_preds(preds, test, halts)}
