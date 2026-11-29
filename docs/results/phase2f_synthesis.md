# Phase 2f results -- Artix-7 synthesis: Fmax and area

Real numbers from Vivado 2025.1, out-of-context, targeting
**`xc7a35tcsg324-1`** -- the Artix-7 device on the Digilent Arty A7-35T, at the
**slowest (-1) speed grade**, which is the conservative choice: a faster grade
can only improve these figures.

Reproduce with:

```bash
bash sim/synth_vivado.sh all        # enc, dec, wrap
bash sim/synth_vivado.sh wrap       # just the full controller (place + route)
```

Raw reports are checked in under [`docs/results/synth/`](synth/).

## Method, and what makes these honest

- **Out-of-context (OOC).** Ports stay ports; no I/O buffers are inserted. The
  numbers describe the logic, not a chip's pads, which is what you want when
  comparing a block against an analytic estimate or against another block.
- **The combinational cores (`enc`, `dec`) are reported after synthesis.** With
  no registers, Fmax is meaningless; what matters is the LUT count and the
  number of **logic levels** (the depth of the LUT cone), which is exactly what
  Phase 1 estimated by hand. OOC synthesis leaves nets unplaced, so the "route"
  component of the delay is a pessimistic model estimate and is ignored here --
  only logic levels and the logic-delay component are quoted.
- **The full controller (`wrap`) is placed AND routed.** Its Fmax is
  **post-route**: it includes real routing delay, not the optimistic pre-route
  estimate. This is the number that would hold on silicon.

## The ECC cores (combinational, post-synthesis)

| module | LUTs | FFs | logic levels | logic delay | what it is |
|---|---|---|---|---|---|
| `secded_encoder` | **41** | 0 | **2** (LUT2 -> LUT6) | 0.248 ns | 8 parity trees over the data word |
| `secded_decoder` | **224** | 0 | **5** | 0.620 ns | syndrome, 72 position compares, correction XOR |
| core (enc + dec) | ~265 | 0 | -- | -- | the Phase 1 ECC logic |

### Cross-check against the Phase 1 estimate

Phase 1 predicted the encoder at **~48 LUT6, 2 logic levels, 0 FFs**. Synthesis
gives **41 LUTs, 2 logic levels, 0 FFs**:

- **Logic levels: 2, exactly as predicted.** Each check bit is an XOR over a
  row of H with weight 27; a 27-input XOR needs `ceil(log6 27) = 2` levels of
  6-input LUTs, and that is what the tool built.
- **LUTs: 41, below the ~48 estimate -- and the gap is the interesting part.**
  The estimate assumed eight independent parity trees. Real synthesis shares
  common XOR sub-terms between the eight check-bit equations (the rows of H
  overlap heavily -- every column has weight 1, 3 or 5), so some LUTs do work
  for more than one check bit. The hand estimate is an upper bound precisely
  because it cannot see that sharing. 0 FFs confirms the encoder is purely
  combinational, as designed.

The decoder is the larger block: 224 LUTs and 5 logic levels, because on top of
the same 8-bit syndrome it adds 72 eight-bit equality comparators (one per
possible single-bit error position) and the 72-bit correction XOR.

## The full controller (`ecc_axil_ctrl`, placed and routed)

| resource | used | available | % |
|---|---|---|---|
| Slice LUTs | **662** | 20800 | 3.18% |
| Slice Registers (FFs) | **265** | 41600 | 0.64% |
| Block RAM (RAMB36E1) | **1** | 50 | 2.00% |

- **The 256 x 72 codeword RAM inferred into exactly one RAMB36E1**, as Phase 2a
  predicted. 256 x 72 = 18432 bits is half of a 36 Kb tile (the other half is
  unused because the depth is 256, not 512). No LUTRAM, no distributed-memory
  blow-up -- the single-port, registered-read template mapped straight to block
  RAM.
- **662 LUTs** = the ~265 of the ECC cores plus the AXI4-Lite slave, the
  register file, the datapath FSM, the WSTRB merge and the read/return muxes.
- **265 FFs**: the staged-write holding registers (64), the RMW base capture
  (64), the injection mask/address registers, the counters and status, and the
  AXI slave's address/data/state registers. The RAM's read-data register lives
  inside the BRAM, so it is not counted among the slice FFs.

### Fmax: 131.6 MHz, and what limits it

Constrained at **3.0 ns** (an intentionally aggressive target so the tool works
the critical path hard). Post-route:

```
WNS = -4.598 ns   ->   achieved period = 3.000 - (-4.598) = 7.598 ns
Fmax = 1 / 7.598 ns = 131.6 MHz
```

The critical path is the one worth being able to explain in an interview:

```
Source:      u_axil/addr_q[9]          (the AXI slave's latched address)
Destination: u_ram mem data input       (the codeword RAM write port)
7 logic levels, 6.777 ns data path delay
```

That path is the **read-modify-write re-encode**: the latched address selects
which half of the word the incoming bytes merge into, the merge feeds the
encoder, and the encoder output drives the RAM write data. In other words, the
thing that limits the clock is exactly the ECC partial-write penalty made
physical -- the encoder sitting between the byte merge and the memory. The read
and decode paths are shorter; the write-back through the encoder is the long
pole, which is precisely what the architecture discussion in Phase 2a said it
would be.

131.6 MHz at the -1 grade is comfortable for a control-plane ECC block on an
AXI4-Lite bus. If it needed to go faster, the obvious move is to register the
encoder output -- splitting the merge-then-encode path across two cycles -- at
the cost of one more cycle of write latency. That is a deliberate
pipeline-vs-Fmax trade, not a bug, and it is left as a Phase 5 characterisation
knob rather than done speculatively here.

## Scope note

These are area and timing for the logic as written, synthesised honestly. No
figure here is hand-tuned, and nothing was constrained away: the 390 failing
endpoints against the deliberately-impossible 3.0 ns target are the expected
consequence of over-constraining to find the true critical path, not a design
that fails timing -- at its achieved 7.598 ns period every path is met.
