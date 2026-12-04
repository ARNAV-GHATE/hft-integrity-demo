"""Week 5: analytical latency model, measured software timings, TOCTOU exposure simulation.

Hardware assumptions follow the IVU RTL in hardware/rtl (64-bit AXI4-Stream, one word/cycle):
  CRC-32 core   : 8 bytes/cycle (finalisation overlaps the next block's first word)
  SipHash-2-4   : 1 SipRound/cycle -> 2 cycles per 8-byte word, +2 (length word) +4 (final)
If hardware/results/latency_cycles.csv exists (written by the UVM latency test), the measured
cycle counts replace these defaults, so both tracks use the same numbers.
"""
import csv
import os
import time

import numpy as np
import torch

WORD = 8  # bytes per AXI4-Stream beat


# ============================================================================ hardware model
class CheckerModel:
    def __init__(self, mode, lanes=1, measured=None):
        self.mode, self.lanes, self.measured = mode, lanes, measured or {}

    def cycles_per_block(self, block):
        if block in self.measured:
            return self.measured[block]
        words = block // WORD
        if self.mode == "crc32":
            return words                            # finalisation overlaps the next block
        return 2 * words + 2 + 4

    def stream_cycles(self, block):
        return block // WORD                        # memory delivers one word per cycle


def load_measured(path):
    """CSV columns: mode,block,cycles_per_block (from the UVM latency test)."""
    out = {"crc32": {}, "siphash": {}}
    if not os.path.exists(path):
        return out
    with open(path) as fh:
        for r in csv.DictReader(fh):
            out[r["mode"].strip()][int(r["block"])] = int(r["cycles_per_block"])
    return out


def added_latency_ns(model_bytes, block, mode, schedule, forwarding, f_mhz=250.0, lanes=1,
                     measured=None):
    """Extra time on the inference critical path, in ns.

    inline + cut-through     : weights pass through with a 2-cycle pipeline; the verdict for a
                               block arrives after it has been used (detect-after-use).
    inline + store-and-forward : every block waits for its own verdict. Checker throughput must
                               keep up with the stream, otherwise it falls behind block by block.
    load / scrub             : nothing on the critical path.
    """
    if schedule in ("load", "scrub") or mode == "none":
        return 0.0
    ck = CheckerModel(mode, lanes, (measured or {}).get(mode))
    cyc_ns = 1e3 / f_mhz
    pipe = 2                                         # register stages in the IVU datapath
    if forwarding == "cut-through":
        return pipe * cyc_ns
    n_blocks = int(np.ceil(model_bytes / block))
    stream = ck.stream_cycles(block)
    check = ck.cycles_per_block(block) / lanes       # lanes verify different blocks in parallel
    # One block is buffered before release (constant offset). If the checker is slower than
    # the stream it back-pressures memory and the deficit accumulates on every block.
    deficit = max(0.0, check - stream) * n_blocks
    return (pipe + stream + deficit) * cyc_ns


def buffer_bytes(block, forwarding):
    return block if forwarding == "store-and-forward" else 0


# ============================================================================ TOCTOU / E6
def exposure_sim(schedule, scrub_interval_s, inference_rate_hz, horizon_s, n_trials, rng,
                 scrub_duration_s=0.0, forwarding="store-and-forward"):
    """A flip lands at a uniform random time in [0, horizon) after load-time verification.
    Returns the number of inferences that use corrupted weights before detection, per trial.

    inline + store-and-forward : 0 (the corrupted block never reaches compute)
    inline + cut-through       : 1 (one inference uses it; the alarm fires at end of block)
    load                       : every inference until the horizon (no further checks)
    scrub                      : until the next scrub pass completes
    """
    t_flip = rng.uniform(0, horizon_s, n_trials)
    if schedule == "inline":
        return np.zeros(n_trials) if forwarding == "store-and-forward" else np.ones(n_trials)
    if schedule == "load":
        delay = horizon_s - t_flip
    else:
        next_scrub = np.ceil(t_flip / scrub_interval_s) * scrub_interval_s
        delay = np.minimum(next_scrub + scrub_duration_s, horizon_s) - t_flip
    return np.floor(delay * inference_rate_hz)


# ============================================================================ measured software timing
def time_ns(fn, repeats=200, warmup=20):
    for _ in range(warmup):
        fn()
    ts = np.empty(repeats)
    for i in range(repeats):
        t = time.perf_counter_ns(); fn(); ts[i] = time.perf_counter_ns() - t
    return float(np.median(ts)), float(np.percentile(ts, 99))
