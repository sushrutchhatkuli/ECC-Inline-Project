# Phase 2 — AXI4-Lite ECC controller: architecture and register map

**Status:** 2a specification complete. 2b implemented and passing
(`rtl/axil_slave.sv`, `rtl/ecc_axil_ctrl.sv`, `tb/tb_axil_regs.sv`:
175 directed checks, 0 SVA violations -- log in
[`results/phase2b_sim_xsim.log`](results/phase2b_sim_xsim.log)).

Sections 1-7 were committed as Phase 2a *before* any Phase 2 RTL existed.
Every decision in them is one that would otherwise get buried inside the code,
and a register map is a contract: once software is written against it, changing
it is expensive. Settling it first is how real IP is developed, and it is why
each Phase 2 increment since has been small and reviewable. Section 8 records
what 2b actually built.

---

## 1. What Phase 2 turns Phase 1 into

Phase 1 produced two combinational functions: a 64-bit-in / 72-bit-out encoder
and a 72-bit-in / 64-bit-out decoder. Useful, but not yet an IP block — nothing
stores the codewords, nothing counts errors, nothing tells software that a
fault occurred.

Phase 2 wraps them into a **protected memory with a bus interface**:

```
                 +---------------------------------------------------+
                 |  ecc_axil_ctrl                                    |
  AXI4-Lite      |                                                   |
  ===========>   |  +-----------+    +--------+    +--------------+  |
   (32-bit)      |  | AXI4-Lite |    | ECC    |    | codeword RAM |  |
                 |  | slave FSM |<==>| datapath|<=>| 72 bits wide |  |
                 |  +-----------+    +--------+    +--------------+  |
                 |        |            |    |                       |
                 |        v            v    v                       |
                 |   +---------+   encoder decoder  (from Phase 1)   |
                 |   | regs:   |                                     |
                 |   | CTRL    |   +------------------+              |
                 |   | STATUS  |<--| counters, status |              |
                 |   | counters|   +------------------+              |
                 |   | inject  |            |                        |
                 |   +---------+            v                        |
                 |                     irq_o (level)                 |
                 +---------------------------------------------------+
```

The demonstration this enables, entirely over the bus:

1. software writes a 64-bit value into the data window -> it is **encoded** and
   the 72-bit codeword is stored;
2. software **injects** a bit-flip into the stored codeword;
3. software reads the value back -> the error is **corrected**, the corrected
   data is returned, `CE_COUNT` increments;
4. software injects two flips -> the read is flagged **uncorrectable**,
   `UE_COUNT` increments, and `irq_o` asserts.

That is the whole value proposition of in-line ECC, visible from software.

---

## 2. AXI4-Lite, only the parts that matter here

AXI4-Lite is the cut-down AMBA interface for control registers: single
transfers, no bursts, no transaction IDs, no out-of-order completion. Five
independent channels, each a simple VALID/READY handshake:

| channel | direction | carries |
|---|---|---|
| AW | master -> slave | write address (`AWADDR`, `AWPROT`) |
| W  | master -> slave | write data (`WDATA`, `WSTRB` byte enables) |
| B  | slave -> master | write response (`BRESP`) |
| AR | master -> slave | read address (`ARADDR`, `ARPROT`) |
| R  | slave -> master | read data (`RDATA`, `RRESP`) |

### The handshake rule that causes most AXI bugs

A transfer happens on the rising edge where `VALID` and `READY` are both high.
The rule that is easy to get wrong:

> A source **must not** wait for `READY` before asserting `VALID`.
> A destination **may** wait for `VALID` before asserting `READY`.

So `VALID` must never combinationally depend on `READY` — that creates a
combinational loop between master and slave and deadlocks. `READY` depending on
`VALID` is legal. Once asserted, `VALID` must stay asserted until the handshake
completes; the payload must stay stable across that time.

This controller takes the safe side of that rule: all `VALID` outputs are
registered and never look at the corresponding `READY` in the same cycle.

### Responses

| `BRESP` / `RRESP` | value | used here for |
|---|---|---|
| `OKAY`   | `2'b00` | normal completion |
| `SLVERR` | `2'b10` | write aborted because the read-modify-write found an uncorrectable error; access to a reserved register |
| `DECERR` | `2'b11` | address outside the 4 KB aperture (not generated internally; the interconnect normally handles this) |

### Ordering and depth

The slave accepts **one transaction at a time** (no pipelining, no outstanding
requests). For a control interface that is the right trade: it removes a large
class of ordering bugs, and the throughput that matters is the data path, not
the register path. AW and W are accepted in either order; the write begins once
both have arrived.

---

## 3. Bus width, and the read-modify-write problem

**Decision: 32-bit AXI data bus.** This is the canonical AXI4-Lite width and it
forces an honest confrontation with a real memory-controller problem.

The ECC word is 64 data bits, protected as a single 72-bit codeword. The check
bits are computed over **all 64 data bits at once** — that is what gives
`d_min = 4`. So a 32-bit bus cannot write half a protected word independently:
there is no such thing as "the check bits for the low half".

Writing 32 bits therefore requires a **read-modify-write**:

```
1. READ    the stored 72-bit codeword for that word address
2. DECODE  it to recover the current 64-bit data (correcting if needed)
3. MERGE   the new 32 bits (masked by WSTRB) into the 64-bit data
4. ENCODE  the merged 64-bit data into a fresh 72-bit codeword
5. WRITE   the codeword back
```

**This is not an artifact of our design — it is why ECC DRAM has a partial-write
penalty.** A sub-word write to ECC-protected memory always costs a read first.
Real controllers mitigate it by caching, write combining, or by using narrower
ECC granules; none of those change the fundamental fact. Being able to explain
this is worth more than avoiding it, so the design implements it explicitly.

### The dangerous corner: RMW over corrupt data

Step 2 can fail. If the stored codeword has an **uncorrectable** error, the
recovered 64-bit data is wrong, and encoding it in step 4 would produce a
*valid codeword containing garbage* — turning a detected fault into permanent
silent corruption, with a clean syndrome, forever.

**Decision: abort the write.** On a UE during an RMW read:

- the RAM is **not** modified;
- `UE_COUNT` increments and `STATUS.UE` latches;
- the write completes with `BRESP = SLVERR`, so software is told;
- the interrupt fires if enabled.

#### Correction to this paragraph (found while building 2c)

The Phase 2a version of this section claimed:

> A full-width 64-bit write (both halves, all bytes) needs no read at all, so
> it is the one way to recover a word that has gone uncorrectable.

**That is impossible on a 32-bit bus, and the claim was wrong.** One AXI4-Lite
transaction carries 32 bits of write data. There is no such thing as a
"full-width 64-bit write" through this interface, so *every* write to the data
window is a read-modify-write. Combined with abort-on-UE, that left a word with
an uncorrectable error **permanently unwritable**: every attempt to repair it
would first read it, fail to decode it, and abort. The one escape route the
spec promised did not exist.

The bug was in the specification, not in any code -- it was caught before the
datapath was written, which is exactly what writing the spec first is for.

**The fix: a staged full-word write.** Software assembles all 64 bits in two
registers and then commits them in a single operation:

```
1. write WDATA_LO  (data bits [31:0])     -- plain register write, no RAM access
2. write WDATA_HI  (data bits [63:32])    -- plain register write, no RAM access
3. write WR_COMMIT = word index           -- ENCODE the 64 staged bits and STORE
```

Step 3 has all 64 data bits in hand, so it encodes and writes with **no read
and no decode**. Nothing can abort it, which makes it the UE recovery path the
spec intended, and it is the shortest write in the design (1 datapath cycle
against 3 for an RMW). The asymmetry is still real and still intentional; it
just needed three registers to express instead of a bus width we do not have.

---

## 4. Address map

Aperture: **4 KB** (12 address bits). Registers in the first 256 bytes, the
protected data window in the upper half.

| offset range | contents |
|---|---|
| `0x000` - `0x0FF` | control and status registers |
| `0x100` - `0x7FF` | reserved (reads 0, writes ignored, `SLVERR`) |
| `0x800` - `0xFFF` | protected data window, 2 KB = 256 words x 64 bits |

Word address `i` of the protected memory occupies 8 bytes at
`0x800 + 8*i`: the low half at `0x800 + 8*i`, the high half at
`0x800 + 8*i + 4`.

Depth is a parameter (`MEM_DEPTH`, default 256). 256 entries x 72 bits is
chosen because it fits exactly one Artix-7 36Kb block RAM in its 512x72 wide
configuration using half the depth, so Phase 2's area report will show the ECC
logic cost rather than being swamped by distributed RAM.

---

## 5. Register map

All registers are 32 bits, little-endian, accessed at 4-byte alignment.
Access types: **RW** read/write, **RO** read-only, **WO** write-only
(reads return 0), **W1C** write-1-to-clear, **RW1C** readable, write-1-to-clear.

| offset | name | access | description |
|---|---|---|---|
| `0x00` | `ID` | RO | Block identity and version. `0xECC0_0200` (Phase 2 r0). Lets software confirm it is talking to this IP before touching anything else. |
| `0x04` | `CTRL` | RW | Global control. See bit table below. |
| `0x08` | `STATUS` | RO | Live and sticky status. See bit table below. |
| `0x0C` | `CE_COUNT` | RO | Corrected-error count, saturating at `0xFFFFFFFF`. Cleared by `CTRL.CLR_CNT`. |
| `0x10` | `UE_COUNT` | RO | Uncorrectable-error count, saturating. Cleared by `CTRL.CLR_CNT`. |
| `0x14` | `ERR_ADDR` | RO | Word index of the most recent error (CE or UE). **Valid only while `STATUS.CE_STICKY` or `STATUS.UE_STICKY` is set** -- see the note under the `STATUS` table. |
| `0x18` | `ERR_SYND` | RO | `[7:0]` syndrome of the most recent error; `[15:8]` corrected bit position (`0xFF` if none); `[16]` set if the most recent error was uncorrectable. |
| `0x1C` | `IRQ_EN` | RW | Interrupt enables, one bit per source. |
| `0x20` | `IRQ_STATUS` | RW1C | Pending interrupts. Write 1 to a bit to clear it. |
| `0x24` | `INJ_ADDR` | RW | Word index targeted by an injection. |
| `0x28` | `INJ_MASK_LO` | RW | XOR mask for codeword bits `[31:0]` (data low). |
| `0x2C` | `INJ_MASK_HI` | RW | XOR mask for codeword bits `[63:32]` (data high). |
| `0x30` | `INJ_MASK_CHK` | RW | `[7:0]` XOR mask for codeword bits `[71:64]` (check bits). |
| `0x34` | `INJ_CTRL` | WO | Writing `1` to bit 0 performs the injection on word `INJ_ADDR`. Gated by `CTRL.EN` and bounds-checked like `WR_COMMIT`: `SLVERR` if `INJ_ADDR >= MEM_DEPTH` or `EN` is 0, and the RAM is then left untouched. The access holds for the two RAM cycles the read-XOR-write takes before it responds. |
| `0x38` | `WDATA_LO` | RW | Staged write data, bits `[31:0]`. Holds its value until overwritten; writing it touches no memory. |
| `0x3C` | `WDATA_HI` | RW | Staged write data, bits `[63:32]`. Same. |
| `0x40` | `WR_COMMIT` | WO | Writing a word index encodes `{WDATA_HI, WDATA_LO}` and stores the codeword at that index, with no read and no decode. `SLVERR` if the index is `>= MEM_DEPTH` or if `CTRL.EN` is 0. This is the uncorrectable-error recovery path. |
| `0x44` - `0xFF` | reserved | - | Reads 0; access returns `SLVERR`. |

### `CTRL` (`0x04`)

| bits | name | access | description |
|---|---|---|---|
| `0` | `EN` | RW | Master enable. When 0, data-window accesses return `SLVERR` and the RAM is untouched. Registers remain accessible. Reset: 1. |
| `1` | `CORR_EN` | RW | When 1, single-bit errors are corrected on read. When 0, errors are still **detected and counted** but the raw stored data is returned uncorrected. Detect-only is a real system mode, and Phase 5 needs it to measure raw versus corrected error rates. Reset: 1. |
| `2` | `CLR_CNT` | WO | Write 1 to clear `CE_COUNT`, `UE_COUNT`, and the sticky bits in `STATUS`. Self-clearing. |
| `31:3` | reserved | RO | Reads 0, writes ignored. |

### `STATUS` (`0x08`)

| bits | name | access | description |
|---|---|---|---|
| `0` | `CE_STICKY` | RO | At least one correctable error has been seen since the last `CLR_CNT`. |
| `1` | `UE_STICKY` | RO | At least one uncorrectable error has been seen since the last `CLR_CNT`. |
| `2` | `BUSY` | RO | A read-modify-write or injection is in progress. |
| `31:3` | reserved | RO | Reads 0. |

**The sticky bits are what make `ERR_ADDR` and `ERR_SYND` readable.**
`ERR_ADDR` and `ERR_SYND` are *last-error* registers: they are overwritten by
each new error and `CTRL.CLR_CNT` does **not** reset them. It deliberately does
not, because `0` is a perfectly legal word index and an all-zero syndrome is
the no-error encoding, so zeroing them would be indistinguishable from
"an error at word 0". Instead their contract is positional:

> `ERR_ADDR` and `ERR_SYND` describe a real error only while `CE_STICKY` or
> `UE_STICKY` is set. With both clear, their contents are stale and must be
> ignored.

So the software sequence is: read `STATUS`, and only if a sticky bit is set
read `ERR_ADDR` / `ERR_SYND`. This cost real debugging time in 2c -- a
testbench diagnostic read them unconditionally and confidently reported an
error from several tests earlier -- which is why the rule is written down here
rather than left as a property of the implementation.

### `IRQ_EN` (`0x1C`) and `IRQ_STATUS` (`0x20`)

Both use the same bit assignment:

| bit | name | raised when |
|---|---|---|
| `0` | `UE` | an uncorrectable error is detected on any read or RMW read |
| `1` | `CE` | a correctable error is detected and repaired |
| `2` | `CE_OVF` | `CE_COUNT` saturates |
| `31:3` | reserved | never |

`irq_o` is **level-sensitive**, asserted while `|(IRQ_STATUS & IRQ_EN)`. Level
rather than pulse because a pulse can be missed by a slow interrupt controller
or lost across a clock-domain crossing, and because level semantics make the
handler's read-then-clear sequence race-free: the handler reads
`IRQ_STATUS`, acts, writes the bits back to clear, and if a new event arrived
in between, the bit is still set and `irq_o` stays high rather than the event
being dropped.

`UE` is the interrupt that matters. A correctable error is routine
housekeeping — log it, maybe trigger a scrub — whereas an uncorrectable error
means data has been lost and software must act.

### Error injection (`0x24` - `0x34`)

Injection exists so correction can be demonstrated and characterised without
physically corrupting hardware. Real DRAM and NAND controllers ship exactly
this feature for production test.

Writing `INJ_CTRL[0] = 1` performs, on word `INJ_ADDR`:

```
codeword[71:0] <= codeword[71:0] XOR {INJ_MASK_CHK[7:0], INJ_MASK_HI, INJ_MASK_LO}
```

as a **raw read-XOR-write that bypasses the encoder entirely**. Bypassing is
the whole point: routing it through the encoder would recompute valid check
bits and erase the very error being injected.

Injection does **not** touch the counters, status, last-error registers or
interrupt. It is a fault-insertion tool, not an error event; those must only
reflect what the decoder actually observes on a real access. The planted fault
becomes visible, and only then is counted, when a subsequent read decodes the
corrupted word. It is gated by `EN` and bounds-checked exactly like
`WR_COMMIT`, so `EN = 0` keeps the invariant that no bus-driven access reaches
the RAM; an out-of-range or disabled injection returns `SLVERR` and changes
nothing.

Setting one mask bit produces a correctable error. Setting two produces an
uncorrectable one. Setting a mask bit in `INJ_MASK_CHK` corrupts a check bit
rather than a data bit, which is worth testing separately: Phase 1 proved all
72 positions are correctable, and the check bits are 8 of those 72.

---

## 6. Transaction timing

Synchronous RAM with one-cycle read latency. Cycle counts from the acceptance
of the last required address/data beat to the response beat:

| operation | sequence | latency |
|---|---|---|
| register read | decode -> mux | 1 cycle |
| register write | decode -> update | 1 cycle |
| data read | RAM read (1) -> decode (comb) -> `RVALID` | 2 cycles |
| full 64-bit data write | encode (comb) -> RAM write | 2 cycles |
| **partial data write (RMW)** | RAM read (1) -> decode -> merge -> encode -> RAM write (1) | 4 cycles |
| injection | RAM read (1) -> XOR -> RAM write (1) | 3 cycles |

The ECC logic itself remains combinational and adds **zero cycles** — the
latency above is bus handshaking and RAM access. That preserves the Phase 1
property that matters: the engine adds propagation delay, never a stall.

Note that a 32-bit write is 4 cycles against a 2-cycle 64-bit write. That 2x
gap *is* the ECC partial-write penalty, measurable from software, and Phase 5
will quote it.

---

## 7. Phase 2 increments

Committed separately, each verified before the next begins:

| step | deliverable | verification |
|---|---|---|
| **2a** | this specification | review -- **done** |
| **2b** | AXI4-Lite slave: channels, handshakes, address decode, registers. No ECC yet. | protocol testbench: handshake rules, response codes, register read/write, reserved-space `SLVERR` -- **done, 175 checks / 0 SVA violations** |
| **2c** | codeword RAM + ECC datapath: encode on write, decode on read, RMW for partial writes | self-checking TB against the Phase 1 golden model |
| **2d** | counters, sticky status, `ERR_ADDR`/`ERR_SYND`, error injection | directed tests: inject 1 bit -> CE; inject 2 -> UE + `SLVERR` on RMW; saturation; clear |
| **2e** | interrupt generation and `IRQ_EN`/`IRQ_STATUS` semantics | tests for level behaviour, masking, write-1-to-clear, and the handler race |
| **2f** | Vivado synthesis, Artix-7 `xc7a35t` | real Fmax and LUT/FF, reported for the full wrapper **and** the ECC core alone so the ECC cost is visible |
| **2g** | Phase 2 report | consolidated results |

### Open decisions deferred, deliberately

- **Scrubbing** (background walk of memory that rewrites corrected words) is a
  natural fit here and is what real DRAM controllers do to stop correctable
  errors accumulating into uncorrectable ones. It is **out of Phase 2 scope**
  and noted as a candidate addition, because it needs its own FSM, its own
  arbitration against bus traffic, and its own tests.
- **Clock domain crossing** between the bus and a separate memory clock. Phase 2
  is single-clock per the project constraints.
- **Byte-granular ECC.** Protecting each byte separately would remove the RMW
  penalty but costs far more check bits and gives weaker protection per bit.
  The 64/8 granule is the DRAM-realistic choice.


---

## 8. Phase 2b notes

Implemented in two modules rather than one, because the split pays for itself
in 2c:

- **`rtl/axil_slave.sv`** -- generic AXI4-Lite front end. Turns the five
  channels into one `req_valid`/`req_done` request-response pair. `req_valid`
  is held until the core answers, so the core may take any number of cycles.
  That is precisely what 2c's 4-cycle read-modify-write needs, and nothing in
  this module changes to allow it.
- **`rtl/ecc_axil_ctrl.sv`** -- address decode and the full register file.

### What is inert in 2b, and why that was the right call

`ce_event` and `ue_event` are tied low: nothing can observe an error until the
decoder is wired in. But the logic *around* them -- saturating counters,
sticky status, `ERR_ADDR`/`ERR_SYND` capture, interrupt set/clear -- is built
in full. 2c and 2d connect real events to existing logic instead of rewriting
it. Synthesis will fold the counters to constants until then, so **2b's area
figure is not the Phase 2 area figure.**

The data window at `0x800`-`0xFFF` answers `SLVERR` for now. The testbench
checks that explicitly and labels the expectation PROVISIONAL, so the gap is
recorded rather than silent.

### Two decisions worth defending

**Writes to read-only registers return `OKAY`, not `SLVERR`.** Unmapped
*addresses* are a software bug worth flagging, so those give `SLVERR`. A write
that lands on a real register but hits read-only bits is an ordinary masked
field write -- the usual convention is to ignore it silently, and returning an
error there would break read-modify-write sequences in driver code that writes
back a whole word.

**Counters saturate rather than wrap.** A wrapped counter can read zero after
a storm of errors, which is indistinguishable from a healthy part. Saturation
is monotonic and cannot lie in that direction.

### The testbench bug worth remembering

The first run deadlocked on test 17 (concurrent read and write). The cause was
in the **BFM**, not the design: it drove stimulus at the negedge and tested
`ARREADY` at that same negedge, assuming `ARREADY` could not change before the
posedge where the handshake is actually evaluated.

That assumption is false here. This slave gives writes priority, so `ARREADY`
combinationally depends on `AWVALID`/`WVALID` (legal -- READY may depend on
VALID; only the reverse is forbidden). With a read and a write running
concurrently, the write branch asserted `AWVALID` between the negedge and the
posedge and pulled `ARREADY` back down. The read branch had already concluded
its handshake succeeded, dropped `ARVALID`, and waited forever for a response.

The fix: every DUT output the BFM makes a decision on is now sampled into a
flop on the **posedge**, so the BFM evaluates exactly the value the DUT saw at
the edge. A BFM may only test READY off-edge if READY cannot change before the
clock edge -- and that is a property of the particular slave, not something a
reusable BFM should ever assume.

---

## 9. Phase 2c notes

Phase 2c is the phase where the controller stops being a register file and
becomes an actual ECC memory. It adds the codeword RAM (`rtl/ecc_ram.sv`) and
the datapath FSM (`rtl/ecc_axil_ctrl.sv`) that drives the Phase 1
encoder/decoder, so the `0x800`-`0xFFF` window is now real protected storage
rather than the tied-off aperture it was in 2b.

### The datapath, as a three-state FSM

Every data-window access runs through a small FSM, `D_IDLE -> D_DECODE ->
D_ENCODE`, because the RAM has one cycle of read latency and the
encoder/decoder are purely combinational. The states exist to give the RAM read
its cycle and to sequence the read-modify-write.

```
read (or RMW first half):
  D_IDLE   : assert ram_en, ram_addr = word index         (launch the read)
  D_DECODE : ram_rdata is valid; decode it.
             a plain read retires here (returns corrected or raw data);
             an RMW continues to D_ENCODE;
             a UE on an RMW aborts here (SLVERR, RAM untouched).
  D_ENCODE : encode the merged 64-bit data, write the codeword back.
```

A read is two datapath cycles (`D_IDLE` launches, `D_DECODE` retires). An RMW
is three (`D_IDLE`, `D_DECODE`, `D_ENCODE`). A staged `WR_COMMIT` write is one:
it has all 64 data bits already, so it skips `D_IDLE`/`D_DECODE` entirely,
encodes combinationally and stores in a single cycle.

### Why the read always decodes, even in detect-only mode

`rmw_base_q` -- the 64 bits an RMW merges the new bytes into -- is **always**
loaded from the *corrected* decoder output, regardless of `CTRL.CORR_EN`.
`CORR_EN` only controls what a plain **read** returns to the bus. This is
deliberate: a merge is about to re-encode the word, and merging into
known-corrupt data would write a wrong codeword. Detect-only mode is a
reporting policy for reads, not a licence to propagate a corrupted word through
a write. So reads honour `CORR_EN`; the RMW merge never does.

### Events are sampled in D_DECODE, once

`CE_COUNT`, `UE_COUNT`, the sticky bits and the last-error capture are all
driven from a single `ce_event`/`ue_event` pulse that is only true in
`D_DECODE`. They cannot fire in `D_IDLE` (nothing has been read yet) or in
`D_ENCODE` (that is a write, it reads nothing). A read and the read half of an
RMW both pass through `D_DECODE` exactly once, so one access produces at most
one counted event -- no double counting on the RMW's two RAM accesses.

### UE recovery, concretely

A word with an uncorrectable error cannot be repaired by writing to it through
the normal path: every such write is an RMW, the RMW read fails to decode, and
it aborts. The staged write is the escape. Software does:

```
write WDATA_LO  = new low 32 bits
write WDATA_HI  = new high 32 bits
write WR_COMMIT = word index
```

`WR_COMMIT` encodes `{WDATA_HI, WDATA_LO}` and stores the result with no read,
so the old uncorrectable codeword is simply overwritten with a fresh valid one.
Test 8 in `tb_ecc_axil.sv` drives exactly this: corrupt a word to a UE, confirm
reads SLVERR, then recover it with a staged write and confirm it decodes clean.

### What 2c verifies, and how

`tb/tb_ecc_axil.sv` (2444 checks, 0 SVA violations) checks the datapath against
an **independent** reference encoder -- a plain column-XOR over `H_COL`, which
is a different formulation from the RTL's elaboration-time row-mask XOR trees,
so a shared bug in the construction cannot hide. Corruption is injected through
the back door (`dut.u_ram.mem[]`), not through the `INJ_*` registers; verifying
the register-driven injection path against this same behaviour is Phase 2d's
job, kept separate so 2c does not assume the thing 2d is meant to prove.

Coverage: clean power-up reads (all-zeros is a valid codeword, so no spurious
errors), staged full-word writes with `RAM == encode(d)`, RMW half-preservation
and WSTRB byte lanes, **all 72 single-bit positions** corrected with an exact
`ERR_SYND` check, double-bit detection raising SLVERR and `UE_COUNT`, RMW abort
leaving the RAM intact, UE recovery by staged write, detect-only mode, the full
interrupt path (level, mask, W1C), `EN` gating, `WR_COMMIT` bounds, a 256-word
sweep, and exact latency deltas.

### Measured latency

| operation | end-to-end (bus master) | datapath only |
|---|---|---|
| data read | 5 cycles | 2 cycles |
| data write (RMW) | 6 cycles | 3 cycles |
| staged commit write | 4 cycles | 1 cycle |

The end-to-end figures include the AXI handshake and the testbench's own fixed
~3-cycle stepping; those are not the datapath cost. What is attributable to the
ECC logic is the **differences**, which the testbench asserts exactly: read -
staged == 1 (the read latency), RMW - read == 1 (the re-encode write). The
read-to-write gap is the ECC partial-write penalty made measurable.

### The debugging story worth keeping

The 2c testbench first failed with `CE_COUNT = 1` after a "clean" 256-word
sweep. The cause was not in the design and not in the sweep: test 12 was
missing a `clear_counters()`, so it was counting a corrected error test 10 had
deliberately left behind. The diagnostic that was supposed to localise it read
`ERR_ADDR`/`ERR_SYND` unconditionally and pointed confidently at the stale
word-40 error from three tests earlier. That is exactly the trap the sticky-bit
rule in section 5 exists to prevent: last-error registers are only meaningful
while a sticky bit is set, and a tool that ignores that rule invents errors.
Both the missing clear and the unconditional diagnostic are fixed.


---

## 10. Phase 2d notes

Phase 2d makes the injection registers live. In 2b they stored and read back; in
2c they were still inert; now a write of `1` to `INJ_CTRL[0]` actually corrupts
the addressed codeword. This is the last piece of the Phase 2 controller: with
it, every error path can be exercised from software alone, no backdoor required.

### The injection datapath

Injection is a two-cycle read-modify-write of the RAM, but the "modify" is a
raw XOR, not an encode:

```
D_IDLE   : launch a RAM read of INJ_ADDR
D_INJECT : ram_rdata is valid; write back ram_rdata XOR {CHK,HI,LO}
```

It reuses the existing RAM port through the same mux as the normal datapath
(only one transaction is ever in flight, so no arbitration is needed) and adds
exactly one FSM state, `D_INJECT`. The `INJ_CTRL` write is the one register
access that is not single-cycle: it holds until `D_INJECT` completes, the same
way a data access holds until its datapath retires.

### Why it bypasses the encoder, restated as the test argument

A normal write always ends in an encode, so it can only ever store a legal
codeword. That makes the normal write path useless for testing the decoder:
you could never present it a double-bit error, because `encode()` does not
produce one. Injection's raw XOR can forge any 72-bit pattern -- a single flip,
a double flip, a check-bit-only flip, an illegal codeword with any syndrome --
which is exactly the stimulus a detector/corrector has to be tried against.
Test 4 in `tb_ecc_inj.sv` plants a double-bit error this way and confirms the
read returns `SLVERR` with `UE_COUNT` incremented: a fault the encoder could
never have created.

### Why it is silent

If injecting a fault itself moved the counters, software could never tell "a
fault was planted" from "a fault was encountered", and the health telemetry
would lie. So injection touches neither the counters, the sticky bits, the
last-error registers nor the interrupt. This is enforced structurally -- the
injection path runs `D_IDLE -> D_INJECT` and never enters `D_DECODE`, which is
the only state in which `ce_event` / `ue_event` can assert -- and it is checked
every cycle by a concurrent assertion (`a_inj_silent`) as well as by directed
test 2, which injects a single-bit fault and confirms every status register
still reads zero until a real read is issued.

### The verification campaign

`tb/tb_ecc_inj.sv` (342 checks, 0 SVA violations) drives the register path and
checks it against the same independent column-XOR reference encoder 2c used:

1. injection equals a raw XOR of the mask into the stored codeword, over
   several data/mask pairs (the encoder-bypass proof, by construction);
2. injection is silent -- counters, sticky, last-error and IRQ all stay put
   until a genuine read decodes the fault;
3. a read corrects the returned data but does **not** rewrite the RAM, so the
   stored word stays corrupt and each re-read counts another CE (errors are
   counted per access, not per unique fault);
4. a double-bit injection forges an uncorrectable error -> `SLVERR` + `UE`;
5. a check-bit-only flip is still a correctable error, with the syndrome equal
   to that check column and a position index in 64..71;
6. refusals: out-of-range `INJ_ADDR`, injection while disabled, a non-trigger
   `INJ_CTRL` write (bit 0 = 0) and a zero mask all leave the RAM and the
   counters untouched, with the first two returning `SLVERR`;
7. the CE counter counts exactly one event per decoding access across 16 words;
8. when a CE and a UE both occur, the last-error registers reflect the UE;
9. sticky bits latch and `CLR_CNT` clears both counts and sticky, while
   `ERR_ADDR` / `ERR_SYND` deliberately survive it (the 2c last-error contract);
10. the interrupt is level-sensitive, respects the mask, and clears write-1-to-
    clear, for both the UE and CE sources;
11. a white-box deposit drives the CE counter to its maximum and injects one
    more CE, proving the counter **saturates** at `0xFFFFFFFF` rather than
    wrapping and that the `CE_OVF` interrupt fires -- a path 2^32 real events
    could never reach in simulation, labelled as white-box because it reaches
    inside the DUT;
12. the `ID` register still reads `0xECC00200` after all of the above.

### An honest note on coverage

Every injection test uses the register path end to end, so the injection
registers are now in the trust chain. The counter saturation and `CE_OVF`
interrupt are the only behaviours that cannot be reached by stimulus alone;
they are verified by a clearly-labelled white-box counter deposit rather than
by driving 2^32 events, and nothing else in the campaign reaches inside the
DUT.
