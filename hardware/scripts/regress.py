#!/usr/bin/env python3
"""
regress.py - IVU regression: every UVM test x N seeds, plus the Week 2 core test.

  python3 scripts/regress.py                  # all tests, 3 seeds
  python3 scripts/regress.py --seeds 10 --tests ivu_rand_test

Writes results/regress_report.md and results/coverage_report.md (Week 6).
"""
import argparse
import pathlib
import random
import re
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
SIM = ROOT / "sim"
RES = ROOT / "results"

TESTS = ["ivu_smoke_test", "ivu_key_test", "ivu_crc_evade_test", "ivu_drop_halt_test",
         "ivu_replay_test", "ivu_rand_test", "ivu_latency_test", "ivu_full_test"]


def run(sim, test, seed, timeout=1800):
    cmd = ["make", "-s", "-C", str(SIM), f"SIM={sim}", "run", f"TEST={test}", f"SEED={seed}"]
    if test == "ivu_latency_test":
        cmd.append("PLUSARGS=+LAT_CSV=../results/latency_cycles.csv")
    t0 = time.time()
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout
    except subprocess.TimeoutExpired:
        return {"status": "TIMEOUT", "secs": timeout, "checks": "-", "cov": "-", "intent": 0, "log": ""}
    return {
        "status": "PASS" if "TEST PASSED" in out else "FAIL",
        "secs": time.time() - t0,
        "checks": (re.search(r"checks=(\d+)", out) or [None, "-"])[1],
        "cov": (re.search(r"functional coverage = ([\d.]+)%", out) or [None, "-"])[1],
        "intent": len(re.findall(r"\[INTENT\].*as intended", out)),
        "log": out,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sim", default="verilator")
    ap.add_argument("--seeds", type=int, default=3)
    ap.add_argument("--tests", nargs="*", default=TESTS)
    args = ap.parse_args()
    RES.mkdir(exist_ok=True)

    lines = ["# IVU regression", "", "| Test | Seed | Result | Scoreboard checks | Intent checks | Coverage | Time |",
             "|---|---|---|---|---|---|---|"]
    core = subprocess.run(["make", "-s", "-C", str(SIM), "cores"], capture_output=True, text=True).stdout
    ok_core = "CORE TESTS PASSED" in core
    print(f"tb_cores (Week 2): {'PASS' if ok_core else 'FAIL'}  {(re.search(r'(\d+) checks', core) or [0, '?'])[1]} checks")
    lines.insert(2, f"Week 2 core test: **{'PASS' if ok_core else 'FAIL'}** "
                    f"({(re.search(r'(\d+) checks', core) or [0, '?'])[1]} checks against the DPI-C model)\n")

    rng = random.Random(2026)
    seeds = [1] + [rng.randint(2, 2**31 - 1) for _ in range(args.seeds - 1)]
    fails, total, best_cov = 0, 0, {}
    for test in args.tests:
        for seed in (seeds if test not in ("ivu_latency_test", "ivu_replay_test") else seeds[:1]):
            r = run(args.sim, test, seed)
            total += 1
            fails += r["status"] != "PASS"
            if r["cov"] != "-":
                best_cov[test] = max(best_cov.get(test, 0.0), float(r["cov"]))
            row = (f"| {test} | {seed} | {r['status']} | {r['checks']} | {r['intent']} | "
                   f"{r['cov']}% | {r['secs']:.0f}s |")
            print(row, flush=True)
            lines.append(row)
    lines += ["", f"**{total - fails}/{total} UVM runs passed**"]
    (RES / "regress_report.md").write_text("\n".join(lines) + "\n")

    cov = ["# IVU functional coverage (Week 6)", "",
           "Best single-run functional coverage per test (covergroup `ivu_coverage::cg`).", "",
           "| Test | Coverage |", "|---|---|"]
    cov += [f"| {t} | {c:.1f}% |" for t, c in best_cov.items()]
    cov += ["", "Coverage model: mode × forwarding × verdict, mode × block size (64 B – 4 KB), drop policy,",
            "length errors, and scenario (clean, random flips, software replay, CRC-evading, key).",
            "The CRC-evading cross requires a forged block to *pass* CRC-32 and *fail* SipHash."]
    (RES / "coverage_report.md").write_text("\n".join(cov) + "\n")
    print(f"\n{total - fails}/{total} passed. Reports in results/")
    sys.exit(1 if fails or not ok_core else 0)


if __name__ == "__main__":
    main()
