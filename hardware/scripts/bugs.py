#!/usr/bin/env python3
"""bugs.py - rebuild the IVU with each injected bug and run the test meant to expose it."""
import argparse, pathlib, re, subprocess, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUGS = {
    "BUG_KEY_READABLE": ("ivu_key_test",       "key material readable over AXI4-Lite"),
    "BUG_LOCK_BYPASS":  ("ivu_key_test",       "key overwritable after KEY_LOCK"),
    "BUG_SF_EARLY":     ("ivu_drop_halt_test", "store-and-forward releases before the verdict"),
    "BUG_NO_LEN_CHECK": ("ivu_crc_evade_test", "wrong-length blocks not flagged (CRC append forgery passes)"),
}

def main():
    ap = argparse.ArgumentParser(); ap.add_argument("--sim", default="verilator")
    args = ap.parse_args()
    rows, missed = [], 0
    for bug, (test, what) in BUGS.items():
        out = subprocess.run(["make", "-s", "-C", str(ROOT / "sim"), f"SIM={args.sim}", "run",
                              f"TEST={test}", f"BUG={bug}", "PLUSARGS=+ROUNDS=20"],
                             capture_output=True, text=True).stdout
        caught = "TEST PASSED" not in out
        missed += not caught
        ids = sorted(set(re.findall(r"^UVM_(?:ERROR|FATAL) [^\[\n]*\[([A-Za-z_]+)\]", out, re.M)))
        rows.append(f"| `{bug}` | {what} | {test} | {'DETECTED' if caught else 'MISSED'} | {', '.join(ids) or '-'} |")
        print(rows[-1], flush=True)
    rep = ["# IVU bug-injection campaign", "", "| Bug | Effect | Test | Result | Caught by |",
           "|---|---|---|---|---|"] + rows + ["", f"**{len(BUGS) - missed}/{len(BUGS)} detected**"]
    (ROOT / "results").mkdir(exist_ok=True)
    (ROOT / "results" / "bugs_report.md").write_text("\n".join(rep) + "\n")
    sys.exit(1 if missed else 0)

if __name__ == "__main__":
    main()
