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
| `syn/synth.ys` | Yosys gate-level synthesis script |
| `docs/isa.md` | TVX instruction set reference |
| `docs/microarchitecture.md` | Full-chip microarchitecture, with RTL vs spec status per block |

## What the RTL is

`tcu_cu` is one compute unit. In the production configuration it has 4
quadrants (`tcu_core`), each a multithreaded SIMD core where 12 waves share a
32-lane datapath through a 3-stage barrel pipeline: 128 lanes and 48 waves per
CU. Each quadrant has:

- a scalar unit and a vector ALU with lane masking, INT8 dot products and reductions
- an IEEE-754 FP32 unit per lane: a 3-stage pipelined fused multiply-add (also
  add, sub, mul) plus single-cycle min, max, compare and int conversions, all
  exactly rounded with subnormals
- one matrix unit per 8 lanes: INT8 4×8×4 with INT32 accumulate, or FP16/BF16
  4×4×4 with FP32 accumulate as exact dot products rounded once, 4 cycles each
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
| `prod` config (4 × 32 lanes × 12 waves): 10 kernels × 2 memory latencies + 6 random | 26/26 pass |
| `cu4` config (4 × 8 lanes × 3 waves): directed + 150 random | 170/170 pass |
| `quad` config (1 × 8 lanes × 4 waves): directed + 500 random (seed 2026) | 520/520 pass |
| FP32 FMA (pipelined) and FPU vs exact reference | 300,000 vectors, 0 mismatches |
| FP16/BF16 matrix modes vs exact reference | 160,000 dot products, 0 mismatches |
| Formal proofs (k-induction): LSU, CU memory arbiter | proven; 10/10 injected bugs break the proofs |
| Injected-bug checks in simulation | FPU 2/2, MXU 7/7, FMA wake-up and mask 2/2, earlier core 6/8 (2 unreachable) |
| Verilator `-Wall` lint, all configs | clean |

Peak observed throughput in `prod`: 3.75 instructions per cycle across the 4
quadrants (masked ReLU), 2.1 on a bandwidth-bound vector add.

## Status

This is the first block of a chip, not a chip. See section 14 of
`docs/microarchitecture.md` for the next RTL milestones and the concept page
for the product-level design.
