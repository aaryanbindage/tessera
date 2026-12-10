# Tessera

Hardware for the Tessera chip family: the RTL for the Tessera Compute Unit
(the block the Matrix Sea is built from), its instruction set, a golden
reference model, a verification suite and the full-chip microarchitecture
specification.

| Path | Contents |
|---|---|
| `rtl/` | Synthesizable SystemVerilog for a full compute unit (4 quadrants in production config) |
| `tb/` | Testbench with a configurable-latency memory model |
| `tools/tvx.py` | TVX assembler and golden reference model |
| `tools/fp32.py`, `tools/test_fpu.py`, `tools/test_mxu.py` | Exact IEEE-754 reference; FPU and matrix-unit tests |
| `formal/` | SymbiYosys proofs for the load/store unit and memory arbiter |
| `tools/run_tests.py` | Directed and constrained-random differential tests |
| `syn/synth.ys`, `syn/blocks.sh` | Yosys synthesis: whole CU, and per block with a time limit |
| `docs/isa.md` | TVX instruction set reference |
| `docs/microarchitecture.md` | Full-chip microarchitecture, with RTL vs spec status per block |

## What the RTL is

`tcu_cu` is one compute unit. In the production configuration it has 4
quadrants (`tcu_core`), each a multithreaded SIMD core where 12 waves share a
32-lane datapath through a 3-stage barrel pipeline: 128 lanes and 48 waves per
CU. Each quadrant has:

- a scalar unit and a vector ALU with lane masking, INT8 dot products and reductions
- an IEEE-754 FP32 unit per lane: a 7-stage pipelined fused multiply-add (also
  add, sub, mul) plus single-cycle min, max, compare and int conversions, all
  exactly rounded with subnormals
- one matrix unit per 8 lanes: INT8 4×8×4 with INT32 accumulate in 4 cycles, or
  FP16/BF16/FP8/FP4 with FP32 accumulate as exact dot products rounded once,
  through a sequential carry-save exact accumulator (40-88 cycles)
- a pipelined global load/store unit, wave barriers, replay on busy units, counters

The quadrants share a 32-bank, 256 KB tile scratch that serves unaligned
unit-stride accesses in one cycle (round-robin between quadrants), one global
memory port with an in-order response router, and a CU-wide barrier.

Everything is parameterised. The tests run a small `quad` configuration
(1 quadrant × 8 lanes × 4 waves) for speed and the `prod` configuration.
`docs/microarchitecture.md` section 1 lists what the production design adds.

## Run it

You need Python 3 and [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build)
(Icarus Verilog, Verilator, Yosys) on `PATH`, or unpacked at `~/tools/oss-cad-suite`.

```sh
python tools/run_tests.py                     # both configs (prod takes ~10 min)
python tools/run_tests.py --config quad --random 500 --seed 2026
python tools/test_fpu.py --n 300000           # FPU against the exact reference
python tools/test_mxu.py --n 10000            # FP16/BF16 matrix modes
cd formal && sby -f lsu.sby && sby -f memarb.sby
verilator --lint-only -Wall -Wno-UNUSEDPARAM -Irtl --top-module tcu_cu     -GLANES=32 -GNWAVES=12 -GNQUAD=4 -GSCRATCH_WORDS=65536 rtl/*.sv
yosys -l build/synth.log syn/synth.ys         # gate counts in build/synth_stat.txt
```

Each test assembles a TVX program, runs it on the RTL in Icarus Verilog and on
the golden model, and requires both final memory images to match exactly.
Directed tests also check against results computed independently in Python.

## Results

| Check | Result |
|---|---|
| `prod` config (4 × 32 lanes × 12 waves, 64-line L1): 17 kernels × 2 memory speeds + 6 random | 40/40 pass |
| `cu4` config (4 × 8 lanes × 3 waves, 16-line L1): directed + 150 random | 184/184 pass |
| `quad` config (1 × 8 lanes × 4 waves, no L1): directed + 500 random (seed 2026) | 534/534 pass |
| FP32 FMA (pipelined) and FPU vs exact reference | 300,000 vectors, 0 mismatches |
| Matrix FP modes (FP16, BF16, FP8 E4M3/E5M2, FP4 E2M1) vs exact reference | 0 mismatches |
| Formal proofs (k-induction): LSU, CU memory arbiter, round-robin arbiter (N = 3–5) | proven; 14/14 injected bugs break the proofs |
| Injected-bug checks in simulation | FPU 2/2, MXU 12/12, FMA wake-up and mask 2/2, scoreboard 4/4, L1 5/5 |
| Verilator `-Wall` lint, all configs | clean |

Slow-memory runs refuse 40–90% of memory requests at random, to exercise
backpressure and cross-quadrant ordering.

Peak observed throughput in `prod`: 3.76 instructions per cycle across the 4
quadrants (masked ReLU), 2.1 on a bandwidth-bound vector add.

### Run a program

```sh
python tools/demo_mandelbrot.py               # FP32 Mandelbrot, checked against the model
```

On the `cu4` configuration it takes 29,028 cycles for 81,844 instructions
(2.82 IPC) and matches the golden model word for word.

### Gate counts (generic gates, `sh syn/blocks.sh`)

| Block | Cells | Longest path (logic levels) |
|---|---|---|
| `tcu_rrarb` (N = 12) | 256 | 23 |
| `tcu_memarb` (4 quadrants) | 444 | 11 |
| `tcu_lsu` (8 lanes) | 937 | 11 |
| `tcu_fpu` (min/max/compare/convert, one lane) | 1,629 | 68 |
| `tcu_fma` (one lane, 3 stages) | 11,647 | 202 |
| `tcu_scratch` (8 lanes, 1K words, flip-flop storage) | 79,303 | 23 |
| `tcu_l1` (8 lanes, 16 lines, flip-flop storage) | 174,323 | 65 |

No cell library or SRAM macros, so these are structure, not area or speed.
The FMA's worst stage (202 levels) needs more pipeline stages for a GHz-class
clock; scratch and L1 counts are dominated by storage that would be SRAM.

## Status

This is the first block of a chip, not a chip. See section 14 of
`docs/microarchitecture.md` for the next RTL milestones and the concept page
for the product-level design.

## License

Tessera is **source-available, not open source**. All rights are reserved:
you may read it here, but you may not copy, modify, use, simulate, synthesize,
fabricate, redistribute or train AI models on it without written permission.
See [LICENSE](LICENSE).
