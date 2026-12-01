# Tessera microarchitecture specification

Revision C. Covers the X series (X1, X1 Pro, X1 Max) and the A series (A1,
A1 Pro). Product-level targets live in the concept page; this document defines
how each block works.

Each section is marked with its status:

- **RTL** — implemented in `rtl/`, verified by `tools/run_tests.py`.
- **Spec** — specified here, not yet implemented.

## 1. Scope of the RTL

The RTL implements one **Tessera Compute Unit** (`tcu_cu`): NQUAD quadrants
(`tcu_core`) sharing a tile scratch, a global memory port and a CU-wide
barrier. It is parameterised; the tests run it in two configurations:

| Parameter | `quad` test config | `prod` config (RTL) | Production CU (spec) |
|---|---|---|---|
| Lanes per quadrant | 8 | 32 | 32 |
| Quadrants per CU | 1 | 4 (128 lanes) | 4 (128 lanes) |
| Wave slots per quadrant | 4 | 12 (48 per CU) | 12 |
| Data types | INT32, INT8, FP32; FP16/BF16 matrix | same | adds FP8, FP4 |
| Matrix unit | INT8 4×8×4 or FP16/BF16 4×4×4 per 8 lanes | 4 groups per quadrant | 256 FP16 FMA/clk per quadrant |
| FP32 FMA | 7-stage pipeline per lane | same | same |
| Tile scratch | 4 KB, 8 banks | 256 KB, 32 banks | 256 KB per CU, 32 banks |
| Instructions in flight per wave | 1 in pipeline + any number of long ops (scoreboard) | same | same |
| L1 data cache | none (`quad`), 16 lines (`cu4`) | 64 lines × 128 B = 8 KB | 128 KB per CU |
| Global memory port | 1 outstanding request per wave, in-order responses | same, round-robin over quadrants | 64 outstanding misses per CU |
| Texture, ray tracing, ROP | none | none | see section 5 |

Everything outside that table (CPU cores, caches, fabric, memory controllers,
PIM, power management) is specified below but not implemented.

## 2. System organisation (Spec)

```
              X1 Max package (top view, simplified)

  HBM4-0 ═╗   ┌──────────── tile A ────────────┐   ┌──────────── tile B ────────────┐   ╔═ HBM4-2
          ╠═══│ P-cluster (8)  │ E-cluster (3)  │   │ P-cluster (8)  │ E-cluster (3)  │═══╣
  HBM4-1 ═╝   │ 40 CUs (+2 spare) on 6×5 mesh   │◄─►│ 40 CUs (+2 spare) on 6×5 mesh   │   ╚═ HBM4-3
              │ media · display · PCIe · USB4   │   │ media · display · PCIe · USB4   │
              └───────────────┬─────────────────┘   └───────────────┬─────────────────┘
                   hybrid bond│ 16 vertical ports        hybrid bond│ 16 vertical ports
              ┌───────────────┴─────────────────┐   ┌───────────────┴─────────────────┐
              │ base die A: 16 Deep Cache slices│◄─►│ base die B: 16 Deep Cache slices│
              │ home agents · HBM4 controllers  │   │ home agents · HBM4 controllers  │
              └─────────────────────────────────┘   └─────────────────────────────────┘
                        ◄─► silicon bridge, 2.5 TB/s per direction
```

Each compute tile (TSMC N2, ~295 mm²) sits face-down on a base die (N6). The
base die holds the memory-side cache, the coherence home agents and the memory
controllers. Because the Deep Cache slice for an address sits directly under
the tile, most traffic goes **down** through the bond, not across the mesh.

The A1 is one monolithic N3P die with the same blocks at smaller scale: one
6-core P-cluster, 4 E-cores, 32 CUs, a 32 MB on-die system cache, and, on A1
Pro, a 128 MB SRAM die bonded underneath.

## 3. CPU (Spec)

The CPU cores implement Armv9.4-A, which requires an Arm architecture license.

### 3.1 P-core

| Stage | Design |
|---|---|
| Fetch | 16 instructions/cycle from a 192 KB 6-way L1I. Zero-bubble L0 BTB (1K entries), 16K-entry L1 BTB. |
| Branch prediction | TAGE-SC-L direction predictor (64 KB budget), ITTAGE for indirect branches, 64-entry return stack. |
| Decode | 10 instructions/cycle with fusion of compare+branch, adrp+add and load-pair forms. |
| Rename | 10 per cycle. 512 integer and 512 vector physical registers. Move elimination and zero-idiom elimination. |
| Window | ~900 instructions in flight, tracked in a 330-entry group ROB. |
| Execute | 6 integer ALUs (2 with multiply, 1 divide), 2 branch units, 4 × 256-bit SVE2/FP pipes (FMA latency 4), private SME2 unit (512 FP16 FMA/clk). |
| Load/store | 3 loads + 2 stores per cycle. 256-entry load queue, 128-entry store queue, store-set memory dependence predictor. |
| L1D | 128 KB, 8-way, 4-cycle load-to-use, 64 B lines, 2 × 256-bit reads/cycle. |
| TLB | 256-entry L1 DTLB, 4K-entry unified L2 TLB, two hardware page walkers. |
| Prefetch | Stride, stream, spatial-region and pointer-chase prefetchers into L1D and L2. |

Peak clock 5.0 GHz on N2. Two P-clusters of 8 cores share a 32 MB, 16-way,
16-slice L2 per cluster (hit latency 18–24 cycles), connected by a cluster ring.

### 3.2 E-core

4-wide decode, ~160-instruction window, 64 KB L1I and L1D, 3.0 GHz. Three
E-cores per tile share a 4 MB L2. E-cores run the same ISA so threads migrate
freely.

## 4. Matrix Sea compute unit

### 4.1 Pipeline (RTL)

```
  cycle t           t+1                                   t+2
 ┌──────────┐   ┌──────────────────────────────────┐   ┌───────────────┐
 │ F        │   │ E                                │   │ W             │
 │ pick wave├──►│ decode · read s/v regs · execute ├──►│ write s/v regs│
 │ (RR)     │   │ scratch access · branch resolve  │   │ set wave ready│
 │ read imem│   │ start LSU / MXU or replay        │   │               │
 └──────────┘   └────────────┬─────────────────────┘   └───────────────┘
                             │ long ops complete later; scoreboard tracks them
               ┌─────────────┼───────────────────┐
        ┌──────┴──────┐ ┌────┴────────┐ ┌────────┴────┐
        │ LSU         │ │ FMA pipe    │ │ MXU         │
        │ global mem  │ │ 7 cycles    │ │ 4-88 cycles │
        └─────────────┘ └─────────────┘ └─────────────┘
```

- **Wave selection.** A round-robin arbiter picks one ready wave per cycle,
  starting after the last one picked (`tcu_rrarb`, proven starvation-free).
  A wave is ready when it is active, not waiting at a barrier, and has no
  instruction in the F/E/W pipeline.
- **One instruction per wave in the pipeline.** Results written in W are
  never needed by the same wave's next instruction before W completes, so
  there is no forwarding network. The pipeline stays full when 3 or more
  waves are ready, giving one instruction per cycle.
- **Long operations and the scoreboard.** Global loads and stores go to the
  LSU, FP add/mul/FMA to the FMA pipeline and MMAs to the MXU. The wave keeps
  issuing. Each wave has a pending bit per scalar and vector register: a long
  op sets its destination's bit at issue and its completion clears it. An
  instruction whose register fields name a pending register is **replayed**
  (read-after-write and write-after-write); operands are read at issue, so
  write-after-read cannot occur. A replay is a bubble: the pc does not advance
  and the wave is re-picked later. Busy units and a lost scratch arbitration
  also replay.
- **Barriers and memory.** `bar` replays until the wave has no long op in
  flight (stores included), so every access before a barrier has entered the
  memory system's single ordered stream before any wave passes it.
- **Masking.** Each wave has a lane mask. Vector writes, stores and reductions
  only affect active lanes.
- **Barrier.** `bar` sets the wave's barrier bit. When every active wave has
  its bit set, all bits clear in one cycle. Halted waves do not block barriers.
- **Completion.** The launch ends when every wave has halted and the pipeline,
  LSU and MXU are idle.

### 4.2 Register files (RTL)

Per wave: 16 × 32-bit scalar registers and 16 × 256-bit vector registers. The
RTL models them as arrays with combinational reads. Writeback can come from the
W stage, the LSU and the MXU in the same cycle; they always target different
waves because a wave has only one operation outstanding.

In production each quadrant has a 64 KB vector register file in 4 single-ported
SRAM banks with an operand collector, which gathers 3 operands over 1–2 cycles
without a 3-read-port array.

### 4.3 Tile scratch (RTL)

`LANES` single-port SRAM banks, word-interleaved: word w is in bank w mod 8,
row w / 8. A unit-stride vector access touches every bank once at any
alignment, so it always completes in one cycle. A rotation network maps lane i
to bank (base + i) mod 8 on the way in and undoes the rotation on the way out.
Reads are synchronous and land in the W stage.

Production scratch has 32 banks per CU and adds gather/scatter, which
serialises only on bank conflicts.

### 4.4 Matrix unit (RTL)

One MXU per 8-lane group; all groups of a quadrant run in lockstep.

`mma` computes C[4×4 int32] += A[4×8 int8] × B[8×4 int8]. The MXU captures
both operands and the accumulator at issue, then computes one output row per
cycle: 4 outputs × 8 MACs = 32 INT8 MACs per cycle. The result returns after 4
cycles. A is row-major and B column-major, so row r of A and column c of B are
the same 64-bit slice shape and one 8-way dot product produces each output.

FP8 (`mma.e4m3`, `mma.e5m2`, k = 8) and FP4 (`mma.e2m1`, k = 16) use the
same 64-bit slices and the same exact accumulator, with OCP element encodings:
E4M3 has no infinities and only S.1111.111 is NaN; E2M1 is all finite.

`mma.f16` / `mma.bf16` take 4×4 16-bit tiles (the same 64-bit row and
column slices) and accumulate into FP32. Each output is an exact dot product:
products are formed exactly and added with C in a 532-bit fixed-point
(Kulisch) accumulator whose LSB is 2⁻²⁶⁶, the smallest BF16 product, then
rounded once. The result is independent of summation order, so it is
bit-reproducible across tilings.

The FP modes are sequential so the exact accumulator stays small and fast.
For each output row, the four columns add one term per cycle (C first, then
one product per element) into 532-bit accumulators held in carry-save form:
a step is a placement shift and one 3:2 compressor, with no carry chain. A
finalize pipeline shared by the four columns then resolves each sum with a
Kogge-Stone adder (sign and magnitude) and rounds it (tree leading-zero
count, shift, round to nearest even). Per row that is K + 1 accumulate
cycles plus 5 finalize cycles, so an MMA takes 40 cycles for FP16/BF16, 56
for FP8 and 88 for FP4. On SkyWater 130 the unit is 0.55 mm² per 8-lane
group. A wider production unit adds terms per cycle with more compressors
in front of the same accumulator.

Production tensor blocks are 8× wider per quadrant and add MX block scaling.

### 4.4a FP32 FMA pipeline (RTL)

`vfadd`, `vfsub`, `vfmul` and `vfma` issue to `tcu_fmau`: one `tcu_fma` per
lane, fully pipelined with latency 7 (operand registers; unpack and
subnormal normalise; multiply with the addend aligned in parallel; add;
leading-zero count; normalising shift; round). Leading-zero counts are
log-depth trees, so the longest stage is the 24×24 multiplier: 6.7 ns of
logic on SkyWater 130 HD cells. It accepts one instruction per cycle and
never stalls. The issuing wave parks until the result is written back, like a
memory access, and a tag carries the wave, register and lane mask through the
pipeline. Min/max, compares and conversions stay single-cycle in the VALU.

### 4.6 L1 data cache (RTL)

`tcu_l1` sits between the CU memory arbiter and the global memory port.
Direct-mapped, lines of LANES words with per-word valid bits, because wide
accesses may start at any word and touch two lines.

- **Order.** Every request takes a slot in a completion queue and responses
  leave in request order, so the arbiter can route them with a FIFO. A read
  hit's data is captured at accept time; it waits behind older misses.
- **Reads.** A miss is forwarded unchanged and fills the words it returns.
  If a write to the same sets is accepted while the miss is in flight, the
  fill is dropped, since its data predates the write.
- **Writes.** Write-through, no allocate. Words already cached are updated.
  The write is acknowledged as soon as it is accepted: memory applies writes
  in order and everything later in this CU's stream observes it. The CU
  reports done only after the L1 has drained, so the host never sees done
  before writes reach memory.
- **Coherence.** One CU only. With several CUs, L1s would need invalidation
  at kernel boundaries or a directory (section 7).

### 4.5 Load/store unit (RTL)

Pipelined, with up to `NWAVES` transactions outstanding (one per wave, since a
wave parks while its access is in flight). A request register feeds a
valid/ready channel and accepts a new request every cycle. The memory returns
responses in request order, including acknowledgements for stores, so a tag
FIFO routes each response back to its wave, register and lane mask. Wide
requests move 8 consecutive words with a per-lane write mask; narrow requests
move one word.

The first version allowed one outstanding request. Pipelining it raised the
`vadd` kernel from 0.31 to 0.75 instructions per cycle at 3 cycles of memory
latency, and from 0.07 to 0.24 at 20–35 cycles. The production LSU tracks 64
misses per CU with out-of-order completion.

## 5. Graphics blocks (Spec)

| Block | Per CU | Function |
|---|---|---|
| Ray tracing unit | 1 | BVH traversal with 4-wide box tests and 1 triangle test per clock, ray reordering before shading |
| Texture units | 8 | address generation, filtering (bilinear, trilinear, 16× anisotropic), BC and ASTC decompression |
| ROPs | 16 per 8 CUs | blending, depth/stencil, MSAA resolve, delta colour compression |
| Geometry | per tile | mesh shader dispatch, culling, variable-rate shading, sampler feedback |

Mosaic Upscale runs on the tensor blocks as ordinary kernels.

## 6. Memory hierarchy (Spec)

| Level | Capacity | Organisation | Latency | Bandwidth |
|---|---|---|---|---|
| P-core L1D | 128 KB | 8-way, 64 B lines | 4 cycles | 2 × 32 B/clk |
| P-cluster L2 | 32 MB | 16-way, 16 slices | 18–24 cycles | 64 B/clk per slice |
| CU L1 | 64 KB | 128 B lines, write-through | ~30 cycles | 128 B/clk |
| Tile scratch | 256 KB per CU | 32 banks | ~20 cycles | 128 B/clk |
| Deep Cache | 512 MB (X1 Max) | 32 slices, 16-way, 128 B lines, memory-side | ~45 ns | 512 B/clk per slice at 1.6 GHz, 26 TB/s |
| HBM4 | 144 GB (X1 Max) | 4 stacks × 32 channels | ~110 ns | 8.2 TB/s |
| LPDDR6 | 64–256 GB (X1, X1 Pro) | 1,024 or 2,048-bit | ~120 ns | 1.37 / 2.73 TB/s |

The Deep Cache is a **memory-side cache**: it caches DRAM, not CPU or CU
state, so it needs no coherence of its own and every agent sees it the same
way. Addresses are hashed across slices at 4 KB granularity so each tile's
slices mostly serve the memory attached to that tile.

## 7. Coherence and ordering (Spec)

- **CPU.** Arm's weak memory model. P- and E-cluster L2s are kept coherent by
  directory home agents in the base die, one per Deep Cache slice. Each home
  agent holds a snoop filter that tracks lines held by L2s (MESI states).
- **Matrix Sea.** CU L1s are not hardware-coherent. TVX uses scoped
  release consistency: a release writes back dirty L1 data, an acquire
  invalidates L1. Within one CU, `bar` provides the ordering (section 4.1).
- **CPU ↔ CU.** Shared buffers use the same home agents. Grout inserts the
  acquire and release fences at kernel launch and completion, which is what
  lets `malloc`ed memory be shared without copies.

## 8. On-chip network (Spec)

- **Horizontal.** Each tile has a 6×5 mesh. Routers have 5 ports (4 mesh + 1
  local), 512-bit links at the fabric clock, XY routing, and three virtual
  networks (request, response, snoop) so protocol messages cannot deadlock
  each other.
- **Vertical.** 16 vertical ports per tile drop straight into the Deep Cache
  slices below, 4,096 bits wide each. At 9 µm hybrid-bond pitch (~12,000
  bonds/mm²) that is about 6 mm² of bond area per tile.
- **Tile to tile.** The silicon bridge carries 2.5 TB/s per direction. Memory
  pages are first-touch allocated to the tile that uses them, so the bridge
  mostly carries coherence traffic and shared data.

## 9. Memory controllers (Spec)

- **HBM4.** One controller per pseudo-channel (64 per stack) in the base die.
  FR-FCFS scheduling with read/write batching, bank-group-aware command
  timing, per-bank refresh, and refresh management for rowhammer mitigation.
  Addresses interleave across channels at 256 B with an XOR hash.
- **LPDDR6.** Same scheduler with LPDDR6 timing and a 24-bit channel structure.
- **Compression.** Each controller compresses 256 B blocks losslessly
  (base-delta-immediate for integers, bit-plane for floats, zero runs). A 4-bit
  per-block size field lives in a 512 KB metadata cache. This saves bandwidth
  only. Saving capacity needs OS page-allocation support and is deferred.
- **Encryption.** Optional AES-XTS per page, keyed by the secure enclave.

## 10. Processing in memory (Spec, X1 Max)

Each HBM4 base die gets one PIM engine per channel: a 16-lane vector unit
(FP32 / INT8) with an 8 KB buffer, at the base die's 1 GHz. The host writes
commands to a memory-mapped queue. Operations: copy, fill, reduce (sum, max),
prefix scan, top-k, decompress and KV-cache attention scoring.

PIM regions are marked uncacheable or flushed with a range flush before a
command is issued, so PIM never sees stale data.

## 11. Power and clocks (Spec)

- Separate voltage and frequency domains for each P-cluster, the E-cluster,
  the Matrix Sea of each tile, the base dies and I/O.
- Per-CU-pair power gating with ~2 µs wake.
- Digital LDOs per CU for fine-grained voltage trims under a shared rail.
- Droop detectors with adaptive clock stretching instead of large voltage
  guard bands.

## 12. RAS and security (Spec)

- SECDED ECC on all SRAM arrays larger than 1 KB (L2, Deep Cache, scratch).
  Parity on register files and L1, with refetch on error.
- HBM on-die ECC plus link CRC. PCIe advanced error reporting.
- Secure enclave with its own core, boot ROM and key storage. It holds the
  firmware TPM and memory-encryption keys.
- Arm pointer authentication and memory tagging (MTE) on CPU cores.

## 13. Verification status

| Item | Status |
|---|---|
| TVX golden model (`tools/tvx.py`) | done, any lane count and quadrant count |
| FP32 unit (`tcu_fma`, `tcu_fpu`) against an exact rational reference (`tools/fp32.py`) | 300,000 vectors through the pipelined FMA at full rate, 0 mismatches; reference cross-checked against hardware floats on 372k adds/muls; round-half-up and dropped-sticky mutants caught |
| Matrix FP modes FP16/BF16/E4M3/E5M2/E2M1 (`tools/test_mxu.py`) | 0 mismatches against the exact reference; 12/12 injected bugs caught (rounding, sticky, alignment, subnormal clamp, inf−inf, zero sign, exponents, E4M3/E2M1 specials, FP4 width, format mixup) |
| Formal proofs (SymbiYosys, k-induction): `tcu_lsu` | no overflow, every in-flight op has a tag, in-order tag return, valid/ready stability; 5/5 injected bugs fail the proof |
| Formal proofs: `tcu_rrarb` (wave scheduler, scratch arbiter) | one-hot grants to requesters only; starvation freedom (≤ N−1 other grants); proven for N = 3, 4, 5; N = 12 did not finish in 7 min and is not claimed; 4/4 injected bugs break the proof |
| Scoreboard | 4/4 injected bugs caught in simulation (barrier not waiting, vector WAW, scalar RAW, MMA high half) |
| L1 cache | 5/5 injected bugs caught in simulation (stale fill, fill/write race, missing write update, eviction, done before drain) |
| Formal proofs: `tcu_memarb` (CU memory arbiter) | responses reach the issuing quadrant, none unowed, FIFO capacity, round-robin fairness ≤ NQUAD−1; 4 and 3 quadrants; 5/5 injected bugs fail the proof |
| Directed tests: vector add, barrier reduction, INT8/FP16/BF16 matmul on MMA, masked ReLU, scratch rotation, barrier exchange, FP32 kernel | pass in `quad`, `cu4` and `prod` configs, at 3-cycle and 20–35-cycle memory latency |
| Constrained-random differential tests | 500/500 pass (seed 2026), random memory latency and jitter |
| Mutation check: 8 injected RTL bugs | 6 caught; the 2 survivors remove logically unreachable checks |
| Verilator lint (`-Wall`) | clean |
| Yosys synthesis | see README for gate counts |
| Formal proof of the barrier and scoreboard, coverage collection, timing on a real cell library | not started |

## 14. Next RTL milestones

1. Banked vector register file with an operand collector, replacing the array
   model (which today accepts several writes per cycle).
2. A narrower FP accumulator for the matrix unit, proven equivalent to the
   exact one; MX block scaling for FP8/FP4.
3. Formal proofs of the barrier and the scoreboard (on a core with the
   datapath black-boxed).
4. Multi-CU: mesh router, L2 slice, and L1 invalidation at kernel boundaries.
5. Synthesis and timing against an open PDK (SkyWater 130 or IHP SG13G2) with
   SRAM macros, to get real area and frequency numbers.
