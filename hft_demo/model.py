"""FI-2010 data loading, a small MLP, INT8 quantization and a simple backtest."""
import os
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

HORIZON_ROW = -2          # FI-2010 label rows: k = 10, 20, 30, 50, 100 -> use k = 50
HORIZON = 50
CLASSES = ["up", "stationary", "down"]


def load_fi2010(data_dir):
    """Returns standardized features, labels (0=up,1=stat,2=down) and mid-prices."""
    def load(name):
        npy = os.path.join(data_dir, name + ".npy")
        if os.path.exists(npy):
            return np.load(npy)
        import pandas as pd
        a = pd.read_csv(os.path.join(data_dir, name + ".txt"), sep=r"\s+", header=None).values
        a = a.astype(np.float32)
        np.save(npy, a)
        return a

    tr = load("Train_Dst_NoAuction_DecPre_CF_7")                      # days 1-7
    te_days = [load(f"Test_Dst_NoAuction_DecPre_CF_{i}") for i in (7, 8, 9)]  # days 8, 9, 10

    def split(a):
        x = a[:144].T.astype(np.float32)
        y = (a[HORIZON_ROW] - 1).astype(np.int64)
        mid = (a[0] + a[2]) / 2.0          # (best ask + best bid) / 2, normalized prices
        return x, y, mid

    xtr, ytr, _ = split(tr)
    mu, sd = xtr.mean(0), xtr.std(0) + 1e-6
    xtr = (xtr - mu) / sd
    test = []
    for d in te_days:
        x, y, mid = split(d)
        test.append(((x - mu) / sd, y, mid))
    return (xtr, ytr), test


class MLP(nn.Module):
    def __init__(self, d_in=144, h1=64, h2=32, n_out=3):
        super().__init__()
        self.fc1, self.fc2, self.fc3 = nn.Linear(d_in, h1), nn.Linear(h1, h2), nn.Linear(h2, n_out)

    def forward(self, x):
        return self.fc3(F.relu(self.fc2(F.relu(self.fc1(x)))))


def train_mlp(xtr, ytr, epochs=6, seed=0):
    torch.manual_seed(seed)
    m = MLP()
    opt = torch.optim.Adam(m.parameters(), lr=1e-3, weight_decay=1e-5)
    X, Y = torch.from_numpy(xtr), torch.from_numpy(ytr)
    for ep in range(epochs):
        perm = torch.randperm(len(X))
        for i in range(0, len(X), 1024):
            idx = perm[i:i + 1024]
            loss = F.cross_entropy(m(X[idx]), Y[idx])
            opt.zero_grad(); loss.backward(); opt.step()
    return m.eval()


class QuantMLP:
    """INT8 model: every weight is an explicit 8-bit two's-complement value + per-layer scale.

    The int8 tensors are the 'weight memory' the attacker can flip bits in.
    Biases and scales are treated as trusted (kept on-chip), as in most BFA studies.
    """
    LAYERS = ["fc1", "fc2", "fc3"]

    def __init__(self, fmodel: MLP):
        self.q, self.scale, self.bias = {}, {}, {}
        for name in self.LAYERS:
            w = getattr(fmodel, name).weight.detach()
            s = w.abs().max() / 127.0
            self.q[name] = torch.clamp(torch.round(w / s), -128, 127).to(torch.int8)
            self.scale[name] = s
            self.bias[name] = getattr(fmodel, name).bias.detach().clone()

    def weights(self, requires_grad=False):
        ws = {n: (self.q[n].float() * self.scale[n]).requires_grad_(requires_grad) for n in self.LAYERS}
        return ws

    def forward(self, x, ws=None):
        ws = ws or self.weights()
        h = F.relu(F.linear(x, ws["fc1"], self.bias["fc1"]))
        h = F.relu(F.linear(h, ws["fc2"], self.bias["fc2"]))
        return F.linear(h, ws["fc3"], self.bias["fc3"])

    # --- weight memory as raw bytes (what the integrity checker sees) ---
    def to_bytes(self) -> bytes:
        return b"".join(self.q[n].flatten().numpy().view(np.uint8).tobytes() for n in self.LAYERS)

    def offsets(self):
        off, out = 0, {}
        for n in self.LAYERS:
            out[n] = off
            off += self.q[n].numel()
        return out

    def locate(self, byte_index):
        """Global byte offset -> (layer, flat index)."""
        for n, off in sorted(self.offsets().items(), key=lambda t: -t[1]):
            if byte_index >= off:
                return n, byte_index - off

    def clone(self):
        c = object.__new__(QuantMLP)
        c.q = {n: t.clone() for n, t in self.q.items()}
        c.scale, c.bias = dict(self.scale), dict(self.bias)
        return c


def forward_return(mid):
    """Drift-adjusted mid-price change over the next HORIZON events, computed per stock.
    Each FI-2010 day file holds 5 stocks back to back; a price jump > 0.01 marks a
    boundary, and returns never cross it."""
    cuts = [0] + (np.where(np.abs(np.diff(mid)) > 0.01)[0] + 1).tolist() + [len(mid)]
    fwd = np.zeros_like(mid)
    for a, b in zip(cuts[:-1], cuts[1:]):
        seg = mid[a:b]
        if len(seg) > HORIZON:
            r = seg[HORIZON:] - seg[:-HORIZON]
            fwd[a:b - HORIZON] = r - r.mean()   # drift-adjusted: always-long scores ~0
    return fwd


@torch.no_grad()
def evaluate(qm, test):
    """Accuracy, macro-F1 and backtest PnL over all test days."""
    ys, ps, pnl, wrong = [], [], 0.0, 0
    for x, y, mid in test:
        p = qm.forward(torch.from_numpy(x)).argmax(1).numpy()
        ys.append(y); ps.append(p)
        pos = np.where(p == 0, 1.0, np.where(p == 2, -1.0, 0.0))   # up=long, down=short
        fwd = forward_return(mid)
        pnl += float((pos * fwd).sum())
        move = np.sign(fwd)
        wrong += int(((pos != 0) & (pos == -move) & (move != 0)).sum())
    y, p = np.concatenate(ys), np.concatenate(ps)
    acc = float((y == p).mean())
    f1s = []
    for c in range(3):
        tp = ((p == c) & (y == c)).sum(); fp = ((p == c) & (y != c)).sum(); fn = ((p != c) & (y == c)).sum()
        f1s.append(0.0 if tp == 0 else 2 * tp / (2 * tp + fp + fn))
    return {"acc": acc, "f1": float(np.mean(f1s)), "pnl": pnl, "wrong_trades": wrong}


def majority_f1(test):
    """Macro-F1 of always predicting the most common class: the 'failure' line."""
    y = np.concatenate([t[1] for t in test])
    c = np.bincount(y, minlength=3)
    frac = c.max() / c.sum()
    return float((2 * frac / (1 + frac)) / 3), float(frac)
