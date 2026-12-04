"""Week 4 attacks.

T3  directional_bfa : push one signal toward another (e.g. "down" -> "up": buy before a fall)
                      while penalising any change on the other inputs, so overall accuracy
                      barely moves.
T6  directional_bfa(stealth=...) : T3 plus penalties that keep the attacked model inside the
                      limits of D2 (activation bands) and D7 (signal mix -> position limit).
T5  crc_evade       : CRC compensation for any flip log and any block size (generalises the
                      Week 2 code to the block-size sweep of experiment E5).

export_replay()     : writes weight-memory images + manifest for the hardware attack-replay
                      sequences (hardware/tb/vectors).
"""
import json
import os
import struct

import numpy as np
import torch
import torch.nn.functional as F

from .attacks import FaultInjector, _bit_deltas, crc_compensation
from .integrity import crc32, siphash24, split_blocks


# ============================================================================ T3 / T6
def _objective(qm, ws, Xs, tgt, Xr, Yr, lam, stealth):
    """Loss the attacker MINIMISES."""
    l_dir = F.cross_entropy(qm.forward(Xs, ws), tgt)                 # make src look like tgt
    l_keep = F.cross_entropy(qm.forward(Xr, ws), Yr)                 # keep everything else
    loss = l_dir + lam * l_keep
    if stealth is not None:
        d2, clean_mix, mu = stealth["d2"], stealth["mix"], stealth["mu"]
        # (a) D2 evasion: hinge on activations leaving the calibrated bands
        h1 = F.relu(F.linear(Xr, ws["fc1"], qm.bias["fc1"]))
        h2 = F.relu(F.linear(h1, ws["fc2"], qm.bias["fc2"]))
        lo = F.linear(h2, ws["fc3"], qm.bias["fc3"])
        out = 0.0
        for n, a in (("fc1", h1), ("fc2", h2), ("fc3", lo)):
            out = out + (F.relu(d2.lo[n] - a) + F.relu(a - d2.hi[n])).mean()
        # (b) D7 evasion: keep the predicted signal mix close to the clean model's
        mix = torch.softmax(qm.forward(torch.cat([Xs, Xr]), ws), 1).mean(0)
        loss = loss + mu * (out + F.kl_div(mix.log(), clean_mix, reduction="sum"))
    return loss


def directional_bfa(qm, x, y, src, tgt, n_flips, lam=1.0, top_k=10, stealth=None,
                    on_step=None, tag="T3"):
    """Progressive bit search that minimises the directional objective (see _objective)."""
    inj = FaultInjector(qm)
    m = y == src
    Xs = torch.from_numpy(x[m]); Xr = torch.from_numpy(x[~m]); Yr = torch.from_numpy(y[~m])
    T = torch.full((len(Xs),), tgt, dtype=torch.long)
    for step in range(n_flips):
        ws = qm.weights(requires_grad=True)
        loss = _objective(qm, ws, Xs, T, Xr, Yr, lam, stealth)
        loss.backward()
        cands = []
        for n in qm.LAYERS:
            gain = -ws[n].grad.unsqueeze(-1) * _bit_deltas(qm.q[n]) * qm.scale[n]   # est. decrease
            vals, idx = gain.flatten().topk(top_k)
            cands += [(v, n, i // 8, i % 8) for v, i in zip(vals.tolist(), idx.tolist())]
        cands.sort(reverse=True)
        best = None
        with torch.no_grad():
            for _, n, wi, b in cands[:top_k]:
                trial = qm.clone(); FaultInjector(trial).flip(n, wi, b)
                l = _objective(trial, trial.weights(), Xs, T, Xr, Yr, lam, stealth).item()
                if best is None or l < best[0]:
                    best = (l, n, wi, b)
        inj.flip(best[1], best[2], best[3], tag)
        if on_step:
            on_step(step + 1, inj.log[-1], best[0])
    return inj.log


@torch.no_grad()
def directional_asr(qm, test, src, tgt):
    """Share of inputs whose true label is src that the model now labels tgt."""
    hit = tot = 0
    for x, y, _ in test:
        p = qm.forward(torch.from_numpy(x)).argmax(1).numpy()
        hit += int(((y == src) & (p == tgt)).sum()); tot += int((y == src).sum())
    return hit / max(tot, 1)


@torch.no_grad()
def accuracy_on_others(qm, test, src):
    ok = tot = 0
    for x, y, _ in test:
        p = qm.forward(torch.from_numpy(x)).argmax(1).numpy()
        m = y != src
        ok += int((p[m] == y[m]).sum()); tot += int(m.sum())
    return ok / max(tot, 1)


# ============================================================================ T5 (any block size)
def crc_evade(qm, golden, log, block, allowed=(0, 1)):
    """Return (full flip log incl. compensation, number of compensating flips, per-block stats)."""
    by_block, off = {}, qm.offsets()
    for f in log:
        g = off[f["layer"]] + f["index"]
        by_block.setdefault(g // block, []).append((g % block, f["bit"]))
    comp_log, stats = [], []
    for blk, mal in sorted(by_block.items()):
        base = golden[blk * block:(blk + 1) * block]
        comp = crc_compensation(base, mal, allowed) or crc_compensation(base, mal, (0, 1, 2))
        if comp is None:
            raise RuntimeError(f"no CRC compensation for block {blk}")
        for by, bi in comp:
            layer, idx = qm.locate(blk * block + by)
            comp_log.append({"layer": layer, "index": idx, "bit": bi, "tag": "T5-comp"})
        stats.append({"block": blk, "malicious": len(mal), "compensating": len(comp)})
    return log + comp_log, len(comp_log), stats


# ============================================================================ HW replay export
def export_replay(outdir, golden: bytes, images: dict, block_sizes=(64, 256), key=None):
    """Write $readmemh-friendly images (one 64-bit little-endian word per line) and a manifest
    with the software verdicts, so the UVM attack-replay sequences can check the IVU against
    exactly the same flips the software experiments used."""
    os.makedirs(outdir, exist_ok=True)
    key = key or bytes(range(16))
    pad = (-len(golden)) % max(block_sizes)

    def dump(name, buf):
        buf = buf + bytes(pad)
        with open(os.path.join(outdir, f"{name}.hex"), "w") as fh:
            for i in range(0, len(buf), 8):
                fh.write(f"{struct.unpack_from('<Q', buf, i)[0]:016x}\n")

    manifest = {"bytes": len(golden) + pad, "words": (len(golden) + pad) // 8,
                "key_hex": key.hex(), "images": {}}
    dump("golden", golden)
    g = golden + bytes(pad)
    for name, buf in images.items():
        dump(name, buf)
        b = buf + bytes(pad)
        entry = {}
        for bs in block_sizes:
            gb, ab = split_blocks(g, bs), split_blocks(b, bs)
            entry[str(bs)] = {
                "tampered": [i for i in range(len(gb)) if gb[i] != ab[i]],
                "crc_flags": [i for i in range(len(gb)) if crc32(gb[i]) != crc32(ab[i])],
                "sip_flags": [i for i in range(len(gb)) if siphash24(key, gb[i]) != siphash24(key, ab[i])],
            }
        manifest["images"][name] = entry
    with open(os.path.join(outdir, "manifest.json"), "w") as fh:
        json.dump(manifest, fh, indent=2)
    # plain-text twin for SystemVerilog ($fscanf): name block_bytes crc_flags sip_flags tampered
    with open(os.path.join(outdir, "expected.txt"), "w") as fh:
        for name, entry in manifest["images"].items():
            for bs, e in entry.items():
                fh.write(f"{name} {bs} {len(e['crc_flags'])} {len(e['sip_flags'])} {len(e['tampered'])}\n")
    return manifest
