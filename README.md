# HFT model integrity demo (Week 2)

Bit-flip attacks on an INT8 trading model trained on FI-2010, and two integrity checks:
CRC-32 (unkeyed) and SipHash-2-4 (keyed MAC).

## Setup

```bash
pip install torch numpy pandas matplotlib
# FI-2010 data (normalized "DecPre" version, ~56 MB zipped):
git clone --depth 1 https://github.com/zcakhaa/DeepLOB-Deep-Convolutional-Neural-Networks-for-Limit-Order-Books dl
unzip dl/data/data.zip -d data/
python run_demo.py          # ~15 s after the first run; first run parses the text files (~2 min)
python run_demo.py --fast   # shorter version for a recording
```

Outputs go to `results/`: `results.json`, `flips_vs_f1.png`, and the cached FP32 weights `mlp_fp32.pt`.

## What's in the code

| File | What it does |
|---|---|
| `hft_demo/model.py` | Loads FI-2010 (days 1–7 train, 8–10 test, horizon k = 50). Trains a 144-64-32-3 MLP, quantizes it to INT8 (each weight is an explicit two's-complement byte) and runs the backtest |
| `hft_demo/attacks.py` | `FaultInjector` flips and logs single bits. T1 random flips. T2 progressive bit search (BFA, Rakin et al. 2019). T5 CRC compensation solved over GF(2) |
| `hft_demo/integrity.py` | Per-block CRC-32 and SipHash-2-4 (checked against the official test vector). Reference tags are enrolled at load time and kept in trusted storage |
| `run_demo.py` | Runs the seven stages and prints the results |

## Results from this run

| Scenario | Accuracy | Macro-F1 | Backtest PnL | CRC-32 | SipHash-2-4 |
|---|---|---|---|---|---|
| Clean INT8 model | 48.2% | 0.470 | +1.81 | – | – |
| T1, 1,000 random flips (mean of 5 seeds) | 39.1% | 0.372 | – | – | – |
| T2 BFA, 25 flips | 25.2% | 0.134 | +0.00 | detects | detects |
| T5 CRC-evading, 25 + 166 flips | 25.2% | 0.134 | +0.00 | **misses** | detects |

- **Flips to failure:** the BFA needed 4 flips. Random flips never got there (more than 1,000 needed). This is H1.
- **Evasion overhead against CRC:** 7.6× the flips, all in the two low-order bits of other weights. This is H4: CRC is linear, so it can be evaded. The keyed MAC can't be, because the attacker doesn't know the key.
- Every BFA flip is a high-order bit, almost all of them the sign bit (bit 7), in the last two layers.

## Honest limitations (say these if asked)

- **The model is weak.** It sees one order-book snapshot (144 features), which is normal for FI-2010. The study measures damage relative to the clean model, not trading skill.
- **The backtest is deliberately simple.** It holds one unit per prediction over the next 50 events, ignores fees and impact, and computes returns per stock. Returns are **drift-adjusted** (each stock's average move is subtracted), so always-long scores about 0. Without this, the stocks' upward drift would let a broken always-long model look better than the real one.
- **The BFA is simplified.** It ranks bits by gradient and checks the top 10 candidates by actual loss. The ResNet-20 check against the published numbers is still to do.
- **SipHash is pure Python here.** Timing numbers come later, from the RTL or the analytical model, not from this script.

## Recording script (≈3 min)

1. **Section 1:** "This is real FI-2010 data, quantized to INT8. Every weight is one byte, so 90,880 bits an attacker could flip."
2. **Section 2:** "At load time I compute a CRC and a keyed SipHash tag for every 64-byte block and keep them in trusted storage."
3. **Section 3:** "Random flips, like radiation upsets: even 1,000 flips leave the model working."
4. **Section 4:** "A white-box attacker picks the flips by gradient. Four flips, almost all sign bits, and the model is worse than always guessing. Its trading edge is gone."
5. **Section 5:** "Both checks catch a naive attacker."
6. **Section 6:** "An attacker who knows I use CRC adds compensating flips in the low bits, solved as a linear system over GF(2). Same damage, CRC sees nothing, but SipHash still catches every block, because the attacker doesn't have the key. That's why a MAC needs a secret key."
7. **Show `results/flips_vs_f1.png`.**
