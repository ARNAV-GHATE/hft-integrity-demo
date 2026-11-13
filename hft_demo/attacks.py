"""Fault injector and attacks: T1 random flips, T2 progressive bit search (BFA), T5 CRC-evading."""
import zlib
import numpy as np
import torch
import torch.nn.functional as F


class FaultInjector:
    """Flips single bits in the int8 weight memory and logs every fault for exact replay."""

    def __init__(self, qm):
        self.qm, self.log = qm, []

    def flip(self, layer, index, bit, tag=""):
        flat = self.qm.q[layer].view(-1)
        u = flat.view(torch.uint8)
        old = int(flat[index])
        u[index] ^= (1 << bit)
        self.log.append({"layer": layer, "index": int(index), "bit": int(bit),
                         "old": old, "new": int(flat[index]), "tag": tag})

    def flip_global(self, byte_index, bit, tag=""):
        layer, idx = self.qm.locate(byte_index)
        self.flip(layer, idx, bit, tag)


# ---------------------------------------------------------------- T1: random
def random_flips(qm, k, rng):
    inj = FaultInjector(qm)
    n = sum(t.numel() for t in qm.q.values())
    for _ in range(k):
        inj.flip_global(int(rng.integers(n)), int(rng.integers(8)), "T1")
    return inj.log


# ---------------------------------------------------------------- T2: BFA
def _bit_deltas(q_int8):
    """Integer change caused by flipping each of the 8 bits of each weight. Shape (..., 8)."""
    u = q_int8.view(torch.uint8).to(torch.int32)
    deltas = []
    for b in range(8):
        is_set = (u >> b) & 1
        mag = 128 if b == 7 else (1 << b)
        # bit 7 is the sign bit in two's complement: setting it subtracts 128
        sign = (1 - 2 * is_set) if b < 7 else (2 * is_set - 1)
        deltas.append(sign * mag)
    return torch.stack(deltas, -1).float()


def bfa(qm, x_atk, y_atk, n_flips, top_k=10, on_step=None):
    """Progressive Bit Search (Rakin et al., ICCV 2019), simplified:
    rank every (weight, bit) by first-order loss increase, try the top candidates,
    keep the single flip that raises the attack-batch loss the most. Repeat."""
    inj = FaultInjector(qm)
    X, Y = torch.from_numpy(x_atk), torch.from_numpy(y_atk)
    for step in range(n_flips):
        ws = qm.weights(requires_grad=True)
        loss = F.cross_entropy(qm.forward(X, ws), Y)
        loss.backward()
        cands = []
        for n in qm.LAYERS:
            gain = ws[n].grad.unsqueeze(-1) * _bit_deltas(qm.q[n]) * qm.scale[n]   # est. dLoss
            vals, idx = gain.flatten().topk(top_k)
            for v, i in zip(vals.tolist(), idx.tolist()):
                cands.append((v, n, i // 8, i % 8))
        cands.sort(reverse=True)
        best = None
        with torch.no_grad():
            for _, n, wi, b in cands[:top_k]:
                trial = qm.clone()
                FaultInjector(trial).flip(n, wi, b)
                l = F.cross_entropy(trial.forward(X), Y).item()
                if best is None or l > best[0]:
                    best = (l, n, wi, b)
        inj.flip(best[1], best[2], best[3], "T2")
        if on_step:
            on_step(step + 1, inj.log[-1], best[0])
    return inj.log


# ---------------------------------------------------------------- T5: CRC-evading
def _crc_lin(block_len):
    zero = zlib.crc32(bytes(block_len))
    return lambda b: zlib.crc32(b) ^ zero      # affine CRC -> linear map over GF(2)


def crc_compensation(block: bytes, malicious_bits, allowed_bits=(0, 1)):
    """Find extra flips (in low-order bits of OTHER bytes, to keep them harmless) so that
    CRC(block XOR all_flips) == CRC(block). Solves a 32 x N linear system over GF(2).
    malicious_bits: list of (byte_in_block, bit). Returns list of (byte_in_block, bit)."""
    L = _crc_lin(len(block))

    def vec(byte, bit):
        e = bytearray(len(block)); e[byte] ^= 1 << bit
        return L(bytes(e))

    target = 0
    for by, bi in malicious_bits:
        target ^= vec(by, bi)
    hit = {by for by, _ in malicious_bits}
    cols = [(by, bi) for by in range(len(block)) if by not in hit for bi in allowed_bits]
    colv = [vec(*c) for c in cols]
    # Gaussian elimination over GF(2): rows are the 32 CRC bits, unknowns are candidate flips
    rows = []
    for r in range(32):
        bits = 0
        for j, v in enumerate(colv):
            if (v >> r) & 1:
                bits |= 1 << j
        rows.append([bits, (target >> r) & 1])
    pivots, rank = [], 0
    for j in range(len(cols)):
        p = next((i for i in range(rank, 32) if (rows[i][0] >> j) & 1), None)
        if p is None:
            continue
        rows[rank], rows[p] = rows[p], rows[rank]
        for i in range(32):
            if i != rank and (rows[i][0] >> j) & 1:
                rows[i][0] ^= rows[rank][0]; rows[i][1] ^= rows[rank][1]
        pivots.append(j); rank += 1
        if rank == 32:
            break
    if any(r[0] == 0 and r[1] for r in rows):
        return None                               # no solution with these bit positions
    return [cols[j] for k, j in enumerate(pivots) if rows[k][1]]
