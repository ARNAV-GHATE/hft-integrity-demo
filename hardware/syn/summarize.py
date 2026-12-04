"""Collect Yosys NanGate45 area reports into ../results/synth_report.md."""
import pathlib, re
R = pathlib.Path(__file__).parent / "reports"
rows = []
for top, note in (("crc32_core", "64 bit/cycle XOR network + 32-bit state"),
                  ("siphash24_core", "1 SipRound/cycle, 256-bit state"),
                  ("ivu_top", "both cores + AXI wrappers + 64-word FIFO + 64 tags (flops)")):
    t = (R / f"{top}_area.txt").read_text()
    area = float(re.findall(r"Chip area for module '\\\\?%s': ([\d.]+)" % top, t)[-1])
    cells = int(re.findall(r"Number of cells:\s+(\d+)", t)[-1])
    ff = sum(int(n) for n in re.findall(r"\s+DFF\w*\s+(\d+)", t))
    rows.append((top, cells, ff, area, note))
out = ["# Synthesis on NanGate45 (Yosys + ABC, typical corner, 4 ns target)", "",
       "| Module | Cells | Flip-flops | Area (µm²) | Notes |", "|---|---|---|---|---|"]
out += [f"| {a} | {b:,} | {c:,} | {d:,.0f} | {e} |" for a, b, c, d, e in rows]
crc, sip = rows[0][3], rows[1][3]
out += ["", f"SipHash-2-4 costs **{sip/crc:.1f}×** the area of CRC-32 and needs about 2 cycles per word",
        "instead of 1 (see results/latency_cycles.csv). In ivu_top most of the area is the flop-based",
        "FIFO and tag storage, which a production design would map to SRAM macros.",
        "", "Place-and-route timing: run `make orfs` (OpenROAD-flow-scripts, Docker)."]
dst = pathlib.Path(__file__).parent.parent / "results" / "synth_report.md"
dst.write_text("\n".join(out) + "\n"); print("\n".join(out))
