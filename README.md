# Tessera

Hardware for the Tessera chip family: the RTL for the Tessera Compute Unit
(the block the Matrix Sea is built from), its instruction set, a golden
reference model, a verification suite and the full-chip microarchitecture
specification.

| Path | Contents |
|---|---|
| `rtl/` | Synthesizable SystemVerilog for one compute-unit quadrant |
| `tb/` | Testbench with a configurable-latency memory model |
| `tools/tvx.py` | TVX assembler and golden reference model |
| `tools/run_tests.py` | Directed and constrained-random differential tests |
| `syn/synth.ys` | Yosys gate-level synthesis script |
| `docs/isa.md` | TVX instruction set reference |
| `docs/microarchitecture.md` | Full-chip microarchitecture, with RTL vs spec status per block |

## What the RTL is

`tcu_core` is a multithreaded SIMD core: 4 waves share an 8-lane datapath
through a 3-stage barrel pipeline (fetch, execute, writeback). It has:

- a scalar unit and an 8-lane vector ALU with lane masking, INT8 dot products and reductions
- a matrix unit that computes 4×4 INT32 += 4×8 INT8 × 8×4 INT8 in 4 cycles
- an 8-bank tile scratch memory that serves unaligned unit-stride accesses in one cycle
- a global load/store unit on a valid/ready memory port
- wave barriers, replay on busy units, and cycle and instruction counters

It is a scaled-down quadrant of the production compute unit (8 lanes instead
of 32, integer only). `docs/microarchitecture.md` section 1 lists the
differences.

## Run it

You need Python 3 and [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build)
(Icarus Verilog, Verilator, Yosys) on `PATH`, or unpacked at `~/tools/oss-cad-suite`.

```sh
python tools/run_tests.py                     # directed tests + 40 random programs
python tools/run_tests.py --random 500 --seed 2026
verilator --lint-only -Wall -Wno-UNUSEDPARAM -Irtl --top-module tcu_core rtl/*.sv
yosys -l build/synth.log syn/synth.ys         # gate counts in build/synth_stat.txt
```

Each test assembles a TVX program, runs it on the RTL in Icarus Verilog and on
the golden model, and requires both final memory images to match exactly.
Directed tests also check against results computed independently in Python.

## Results

| Check | Result |
|---|---|
| Directed tests (7 kernels × 2 memory latencies) | 14/14 pass |
| Constrained-random differential tests | 500/500 pass (seed 2026) |
| Injected-bug check (5 mutations) | 5/5 caught |
| Verilator `-Wall` lint | clean |

## Status

This is the first block of a chip, not a chip. See section 14 of
`docs/microarchitecture.md` for the next RTL milestones and the concept page
for the product-level design.
