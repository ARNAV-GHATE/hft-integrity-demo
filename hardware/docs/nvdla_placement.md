# NVDLA placement study (Week 6 stretch)

Where could the IVU sit inside an open accelerator such as NVIDIA's NVDLA, and what does each
placement cost? The study is analytical: NVDLA itself is not simulated here. The IVU numbers
below come from this repository: the UVM-measured cycle counts in
`results/latency_cycles.csv` and the NanGate45 areas in `results/synth_report.md`.
NVDLA interface names and widths are from the public NVDLA hardware documentation; check them
against the configuration you target (for example nv_small vs nv_full).

## How weights reach the MAC array in NVDLA

1. Weights live in system DRAM (optionally in on-chip SRAM).
2. The convolution DMA (CDMA, weight path) issues reads through the memory-interface block (MCIF,
   or CVIF for the SRAM port).
3. Read data returns over the data-backbone interface (DBBIF), which is AXI4-based.
4. CDMA writes the weights into the convolution buffer (CBUF), and the MAC array reads them from
   there.

The IVU's input is an AXI4-Stream of weight words with TLAST at block boundaries. Each placement
below has to produce that stream.

## Candidate placements

| # | Placement | What the IVU sees | Changes needed | Detect-before-use? |
|---|---|---|---|---|
| A | On the DBBIF, between NVDLA and the SoC interconnect | All DRAM traffic: weights, activations, and descriptors | Address filter for the weight region; block boundaries from address alignment; an AXI read-channel ↔ stream adapter | Only with store-and-forward, which holds R-channel beats until the verdict (stalls every reader) |
| B | Inside CDMA's weight path, after MCIF returns data | Weights only, in fetch order | Edit NVDLA RTL; tag index derived from the weight address | Yes with store-and-forward; cut-through gives detect-after-use |
| C | At the CBUF write port for weights | Weights only, already reordered for the MAC array | Edit NVDLA RTL; tags must be computed over CBUF layout at enrollment | Yes. This is the last point before compute, so it also catches corruption introduced inside NVDLA |
| D | Background scrubber on the DRAM side (off the critical path) | Weight region, read periodically | A separate AXI master; no NVDLA changes | No: the exposure window is the scrub interval (see E6) |

## Cost per placement (using this project's numbers)

- **Throughput.** CRC-32 sustains one 64-bit word per cycle (measured period = W cycles for a
  W-word block), so a 64-bit DBBIF (nv_small-class) needs one CRC lane. SipHash needs 2W+6
  cycles per block, so it needs at least 2 lanes (3 at 64-byte blocks) to keep up with a 64-bit
  stream. A 512-bit backbone (nv_full-class) multiplies the lane count by 8.
- **Latency.** Store-and-forward adds one block of buffering, plus a verdict latency of 2 cycles
  (CRC) or 9 cycles (SipHash) after TLAST. At 64-byte blocks and 250 MHz that is 40 ns, but only
  when the checker keeps up with the stream (see `results/latency_model.csv`).
- **Area.** One SipHash lane is about 10,200 µm² in NanGate45, about 7× a CRC-32 lane. Four
  lanes plus a 2-block buffer per lane is the price of keyed, detect-before-use verification at
  full rate.
- **Trust.** Placements B and C need the IVU inside the accelerator's trust boundary, with the key
  and tag port wired to a root of trust. Placement A can live in the SoC fabric but must filter
  addresses correctly. A filter bug silently disables protection, so the address map needs
  assertions of its own.

## Recommendation

For an inference engine on the trading critical path, use **C (CBUF write port) with SipHash in
store-and-forward mode, 4 lanes, 64-256 B blocks**, plus **D (background scrubbing)** of the DRAM
copy. C closes the time-of-check to time-of-use window for the copy that is actually used, and D
bounds how long a corrupted DRAM copy can go unnoticed between model reloads. If NVDLA RTL cannot
be modified, A with store-and-forward is the fallback, at the cost of stalling every DBBIF reader
on each verdict.

## What would turn this into a measured result

1. Run NVDLA's nv_small configuration with a weight-fetch trace and insert `ivu_top` at B or C.
2. Replay `hardware/tb/vectors/*.hex` as weight memory and confirm the IVU verdicts there match
   this testbench.
3. Measure end-to-end layer latency with and without the IVU, and compare it with the analytical
   model in `software/hft_demo/latency.py`.
