# Phase 2 report -- AXI4-Lite ECC memory controller

**Date:** 2026-11-29
**Status:** PASS (complete)
**Simulator:** Vivado XSim 2025.1 (`xvlog`/`xelab`/`xsim`)
**Synthesis:** Vivado 2025.1, out-of-context, Artix-7 `xc7a35tcsg324-1` (-1 grade)
**Golden model:** Python 3.12.10, `model/hsiao.py` (shared with Phase 1)

Reproduce:

```bash
bash sim/run_xsim.sh all       # functional: 109117 checks across 4 testbenches
bash sim/synth_vivado.sh all   # area + timing: encoder, decoder, controller
```

Raw evidence, committed alongside this report:
[`phase2b_sim_xsim.log`](phase2b_sim_xsim.log),
[`phase2c_sim_xsim.log`](phase2c_sim_xsim.log),
[`phase2d_sim_xsim.log`](phase2d_sim_xsim.log),
[`phase2f_synthesis.md`](phase2f_synthesis.md) and [`synth/`](synth/).
Full architecture and register map: [`../phase2_register_map.md`](../phase2_register_map.md).

---

## 1. What Phase 2 is

Phase 1 was a combinational SEC-DED codec with no bus and no state. Phase 2
turns it into a **register-mapped ECC memory controller on an AXI4-Lite bus**:
a 256 x 64-bit protected memory whose every access is encoded on write and
decoded on read, with software-visible error counters, status, a maskable
interrupt, and a fault-injection engine for test. It is the difference between
"a code" and "a thing a CPU can talk to".

The deliverable is one synthesizable, parameterized, single-clock block,
`ecc_axil_ctrl`, built from the Phase 1 codec plus a generic AXI4-Lite slave, a
codeword RAM, a datapath FSM and a register file.

---

## 2. Deliverable

| item | file |
|---|---|
| ECC controller (top) | `rtl/ecc_axil_ctrl.sv` |
| Generic AXI4-Lite slave | `rtl/axil_slave.sv` |
| Codeword RAM (72 x 256) | `rtl/ecc_ram.sv` |
| Phase 1 codec (reused) | `rtl/secded_encoder.sv`, `rtl/secded_decoder.sv` |
| Parity matrix (generated) | `rtl/ecc_hsiao_pkg.sv` |
| Protocol + register testbench | `tb/tb_axil_regs.sv` |
| ECC datapath testbench | `tb/tb_ecc_axil.sv` |
| Injection + campaign testbench | `tb/tb_ecc_inj.sv` |
| Sim script | `sim/run_xsim.sh` |
| Synthesis flow | `sim/synth_vivado.sh`, `sim/synth/synth.tcl` |
| Architecture + register map | `docs/phase2_register_map.md` |
| Synthesis report | `docs/results/phase2f_synthesis.md` |

---

## 3. Register map (summary)

4 KB aperture: registers in `0x000-0x0FF`, reserved `0x100-0x7FF`, protected
data window `0x800-0xFFF` (256 words x 64 bits). Full bit-level detail in
`docs/phase2_register_map.md`.

| offset | name | access | purpose |
|---|---|---|---|
| `0x00` | `ID` | RO | identity, `0xECC00200` |
| `0x04` | `CTRL` | RW | `EN`, `CORR_EN`, `CLR_CNT` |
| `0x08` | `STATUS` | RO | `CE_STICKY`, `UE_STICKY`, `BUSY` |
| `0x0C` / `0x10` | `CE_COUNT` / `UE_COUNT` | RO | saturating error counters |
| `0x14` / `0x18` | `ERR_ADDR` / `ERR_SYND` | RO | last-error address, syndrome, position, UE flag |
| `0x1C` / `0x20` | `IRQ_EN` / `IRQ_STATUS` | RW / RW1C | interrupt mask and pending bits |
| `0x24-0x34` | `INJ_ADDR`, `INJ_MASK_{LO,HI,CHK}`, `INJ_CTRL` | RW / WO | fault injection |
| `0x38-0x40` | `WDATA_LO`, `WDATA_HI`, `WR_COMMIT` | RW / WO | staged full-word write |

---

## 4. The eight decisions worth defending

1. **Every data-window write is a read-modify-write.** The check bits cover all
   64 data bits at once, so a 32-bit bus cannot update half a protected word
   without first reading, decoding, merging under `WSTRB`, re-encoding and
   storing. This is the ECC partial-write penalty, not an artifact of the
   design, and it shows up again in the synthesized critical path (section 6).

2. **An RMW over an uncorrectable word aborts.** Re-encoding failed-decode data
   would mint a valid codeword full of garbage -- silent corruption with a
   clean syndrome. So a UE during an RMW read leaves the RAM untouched and
   returns `SLVERR`.

3. **Staged writes are the UE-recovery escape.** If every write is an RMW and
   RMWs abort on UE, a corrupted word would be permanently unwritable. The spec
   (Phase 2a) first claimed a "full-width 64-bit write" avoided this, which is
   impossible on a 32-bit bus; the real fix is `WDATA_LO`/`WDATA_HI`/
   `WR_COMMIT`, which encode all 64 staged bits and store with no read.

4. **All-zeros is a valid codeword, so memory comes up clean.** The RAM's
   zero-init maps to the BRAM's INIT strings; because `encode(0) = 0`, an
   untouched word reads 0 with a zero syndrome and no spurious error. No
   initialization pass is needed before enabling ECC.

5. **Injection bypasses the encoder, on purpose.** A normal write always ends
   in an encode, so it can only store legal codewords -- useless for testing a
   decoder. Injection is a raw read-XOR-write that can forge any 72-bit pattern,
   double-bit errors included.

6. **Injection is silent.** It moves no counter, sticky bit, last-error
   register or interrupt. A planted fault is counted only when a real read
   decodes it, so the health telemetry distinguishes "fault planted" from
   "fault encountered". Enforced structurally (injection never enters the
   decode state) and checked every cycle by assertion.

7. **Last-error registers are valid only while a sticky bit is set.**
   `ERR_ADDR`/`ERR_SYND` survive `CLR_CNT` and are not zeroed, because word 0
   and syndrome 0 are both legal values; zeroing would be ambiguous. Software
   must gate on `STATUS` before trusting them.

8. **Counters saturate, the interrupt is level-sensitive.** A wrapped counter
   can read zero after an error storm, indistinguishable from healthy;
   saturation cannot lie that way. A level (not pulse) interrupt makes the
   handler's read-act-clear sequence race-free.

---

## 5. Functional verification

`bash sim/run_xsim.sh all` -- **ALL TARGETS PASS**.

| testbench | sub-phase | checks | SVA violations | what it covers |
|---|---|---|---|---|
| `tb_secded`    | 1  | 106141 | n/a (invariants) | the codec, exhaustive 1/2/3-bit |
| `tb_axil_regs` | 2b | 190 | 0 | AXI4-Lite protocol + every register |
| `tb_ecc_axil`  | 2c | 2444 | 0 | RAM, encode/decode, RMW, staged write, latency |
| `tb_ecc_inj`   | 2d | 342 | 0 | injection + counter/status/interrupt campaign |
| **total** | | **109117** | **0** | |

Phase 2-specific highlights (all driven through the bus, checked against an
**independent** column-XOR reference encoder, a different formulation from the
RTL's row-mask XOR trees):

- all **72 single-bit positions** corrected on read, with an exact `ERR_SYND`;
- double-bit injection forces `SLVERR` + `UE` (a fault `encode()` cannot make);
- RMW abort leaves the RAM intact; staged write recovers a UE word;
- a read corrects the returned data but does **not** scrub the RAM, so re-reads
  re-count -- errors are per access, not per unique fault;
- interrupt mask / level / write-1-to-clear, for both the CE and UE sources;
- a 256-word sweep and exact datapath-latency deltas.

**Measured datapath latency:** read 2 cycles, RMW write 3, staged write 1. The
read-to-write gap is the ECC partial-write penalty, asserted as an exact delta
so the AXI handshake overhead cannot flatter it.

**Protocol assertions** (concurrent SVA, armed throughout): B/R channel hold
until ready, mutual exclusion of B and R, single-port RAM write legality, and
injection silence. Zero violations across 2b/2c/2d.

---

## 6. Synthesis: area and Fmax

Out-of-context, Artix-7 `xc7a35tcsg324-1`, slowest -1 speed grade (conservative).
Full report: `docs/results/phase2f_synthesis.md`.

| block | LUTs | FFs | BRAM | timing |
|---|---|---|---|---|
| `secded_encoder` (combinational) | 41 | 0 | 0 | 2 logic levels |
| `secded_decoder` (combinational) | 224 | 0 | 0 | 5 logic levels |
| `ecc_axil_ctrl` (placed + routed) | **662** | **265** | **1 RAMB36E1** | **Fmax 131.6 MHz** |

- The **encoder matches Phase 1's analytic estimate**: 2 logic levels exactly
  (a weight-27 XOR row = `ceil(log6 27)` levels), and 41 LUTs, slightly under
  the ~48 LUT6 estimate because synthesis shares XOR sub-terms across the eight
  check-bit equations -- sharing the per-tree hand estimate could not see.
- The **256 x 72 RAM inferred into exactly one 36 Kb block RAM**, as Phase 2a
  predicted. No LUTRAM blow-up.
- **Fmax is post-route** (real routing delay). Constrained at 3.0 ns, WNS was
  -4.598 ns, so the achieved period is 7.598 ns -> 131.6 MHz. The critical path
  is `addr register -> WSTRB merge -> encoder -> RAM write port`: the
  read-modify-write re-encode, i.e. decision 1 above made physical.

---

## 7. Honest limits

- **`d_min = 4` is inherited from Phase 1.** This controller corrects 1 bit and
  detects 2; it cannot correct 2, and 4-bit error vectors that happen to be
  codewords are invisible (0.8157% of weight-4 patterns). Quantified
  exhaustively in the Phase 1 report; the motivation for the BCH decoder in
  Phase 3.
- **Counter saturation and the `CE_OVF` interrupt** cannot be reached by 2^32
  real events in simulation; they are verified by one clearly-labelled
  white-box counter deposit. Everything else in the campaign is black-box
  through the bus.
- **No functional-coverage or constrained-random layer yet.** Verification here
  is directed + exhaustive-where-feasible + SVA. A UVM environment with a
  scoreboard and coverage is Phase 4, deliberately not scaffolded early.
- **Synthesis is out-of-context**, so the numbers describe the logic, not a
  full-chip build with I/O pads and a real clock network. That is the right
  scope for comparing a block, and is stated as such.

---

## 8. Toolchain issues resolved during Phase 2

Carried forward because each cost real time and each has a one-line lesson:

- **cmd.exe batch wrappers mangle the repo path's parentheses.** `xvlog.bat` /
  `vivado.bat` interpolate the working directory; this repo lives under a path
  with `( )`. Fixed by running every tool from a scratch dir with a clean path
  and handing sources over as 8.3 short paths. Both `run_xsim.sh` and
  `synth_vivado.sh` do this.
- **A BFM may only test `READY` off-edge if `READY` cannot change before the
  clock edge.** A concurrent read+write deadlocked the 2b testbench because
  write-priority made `ARREADY` fall between the negedge and the posedge. Fixed
  by sampling every DUT output the BFM decides on into a posedge flop.
- **Last-error registers are not counters.** A 2c diagnostic read
  `ERR_ADDR`/`ERR_SYND` unconditionally and reported a stale error from three
  tests earlier. The fix was the sticky-bit validity rule (decision 7), now
  documented and tested.
- **Write the spec first and it catches its own bugs.** The impossible
  "full-width 64-bit write" claim was found while reading the 2a spec before
  writing 2c, not after taping out a design around it.

---

## 9. Sub-phase chronology

| sub-phase | delivered |
|---|---|
| 2a | specification, register map, the RMW / UE / staged-write analysis |
| 2b | generic AXI4-Lite slave + register file, protocol SVA (190 checks) |
| 2c | codeword RAM + datapath FSM driving the codec (2444 checks) |
| 2d | injection engine + counter/status/interrupt campaign (342 checks) |
| 2f | Artix-7 synthesis: 131.6 MHz, 662 LUT / 265 FF / 1 BRAM |
| 2g | this consolidated report |

(2e folded into 2d: the counter and interrupt paths were live from 2c, so they
are verified alongside injection rather than in a separate pass.)

Phase 2 is complete. Next is Phase 3: a BCH multi-bit corrector (GF(2^m),
Berlekamp-Massey, Chien search) that lifts the `d_min = 4` limit this phase
inherited.
