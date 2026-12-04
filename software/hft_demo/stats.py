"""Week 6: statistical helpers (proposal section 7.3)."""
import math

import numpy as np

try:
    from scipy.stats import t as _t
except ImportError:          # scipy is optional
    _t = None


def mean_ci(values, conf=0.95):
    """Mean and half-width of a Student-t confidence interval."""
    v = np.asarray(values, dtype=float)
    n = len(v)
    if n < 2:
        return float(v.mean()) if n else float("nan"), 0.0
    crit = _t.ppf(0.5 + conf / 2, n - 1) if _t else 1.96
    return float(v.mean()), float(crit * v.std(ddof=1) / math.sqrt(n))


def wilson(k, n, z=1.96):
    """Wilson score interval for a proportion k/n -> (p, lo, hi). Behaves well near 0% and 100%."""
    if n == 0:
        return float("nan"), 0.0, 1.0
    p = k / n
    d = 1 + z * z / n
    c = (p + z * z / (2 * n)) / d
    h = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / d
    return p, max(0.0, c - h), min(1.0, c + h)


def fmt_ci(m, h, digits=3):
    return f"{m:.{digits}f} ± {h:.{digits}f}"


def fmt_rate(k, n):
    p, lo, hi = wilson(k, n)
    return f"{p*100:.0f}% [{lo*100:.0f}–{hi*100:.0f}]"
