# Tessera test chip on Caravel (SkyWater 130)

This directory holds what is needed to put one Tessera compute unit on a
SkyWater 130 nm shuttle through the Caravel harness: the user project
wrapper, the SRAM macro hookup and the OpenLane configuration generator.

**Status: the RTL is ready for the physical flow. Nothing here has been
through place-and-route yet.** The steps below are the plan, not a record.

## What goes on the chip

| | |
|---|---|
| Compute unit | 1 quadrant × 8 lanes × 4 waves, scoreboard, FP32 FMA, matrix unit (int8, FP16, BF16, FP8, FP4), 1,024-word scratch, 16-line L1 |
| Global memory | 4,096 words (16 KB) in 8 banks of `sky130_sram_2kbyte_1rw1r_32x512_8` |
| Host interface | Wishbone slave at `0x3000_0000` (map in `rtl/tessera_tc.sv`), done interrupt on `user_irq[0]` |
| Pins | `mprj_io[8]` busy, `mprj_io[9]` done |
| Clock | Wishbone clock; target 25 ns (40 MHz) for the first run |

## Verified before the physical flow

```sh
python tools/run_tests.py --config tc        # whole chip through Wishbone
python tools/run_tests.py --config tc_sram   # same, gmem banks as OpenRAM macro models
```

`tb/tb_tc.sv` does what the management CPU will do: reads the ID register,
loads the program and memory over Wishbone, launches, polls for done (and
reads memory mid-run to exercise arbitration), then reads everything back.
Every result is compared word for word with the golden model.

## Block estimates on sky130_fd_sc_hd (typical corner)

From `syn/sky130.sh`: logic between flip-flops only, before placement, so
add clock-to-q, setup and wires (roughly 1–2 ns at this node).

| Block | Area | Worst logic delay |
|---|---|---|
| FP32 FMA, one lane (×8) | 0.056 mm² | 6.7 ns |
| Vector ALU, 8 lanes | 0.31 mm² | 7.4 ns |
| Matrix unit, sequential, per 8 lanes | 0.58 mm² | not yet known: needs placement-aware timing (see below) |
| Load/store unit | 0.019 mm² | 1.2 ns |
| Memory arbiter | 0.005 mm² | 1.4 ns |
| Round-robin arbiter (12) | 0.001 mm² | 2.7 ns |

The whole core has not been synthesised as one unit yet: the machine used so
far ran out of memory. That is step 2 below.

## Runbook (macOS, Apple silicon, 64 GB)

0. **One-command check.** `./mac/run_all.sh` downloads OSS CAD Suite and the
   sky130 liberty into `~/tools`. It then runs the full regression,
   random-program soaks, formal proofs, per-block and whole-core sky130
   synthesis, and the netlist export, all in parallel. It writes
   `build/mac/summary.md`. Use `--quick` for tests only, and `--push` to commit
   the summary to `results/` and push it.

1. **Tools.** Install Nix, then OpenLane 2 (LibreLane) from its Nix flake,
   following its documentation. That brings yosys, OpenROAD, Magic, KLayout,
   Netgen and the sky130 PDK through `volare`. Install `iverilog` and
   `verilator` too (`brew install icarus-verilog verilator`).

2. **Whole-core synthesis and timing.** From the repo root:

   ```sh
   sh syn/export.sh                      # build/caravel/tessera_tc.v, SRAMs as black boxes
   sh syn/sky130.sh <sky130_fd_sc_hd tt lib> tcu_core
   ```

   Look at the worst path. Known long paths to watch: the E stage (decode,
   register read, vector ALU, scratch, branch in one cycle), the 24×24
   multiplier in the FMA, and the matrix unit's term counter, which drives
   the selects of four 532-bit placement shifters. Pre-placement ABC timing
   cannot judge that last one (it chains buffers on high-fanout nets); if
   OpenROAD shows it failing, register a copy of the shift amount per column.

3. **SRAM macro.** Clone `efabless/sky130_sram_macros` and use
   `sky130_sram_2kbyte_1rw1r_32x512_8` (LEF, GDS, liberty, Verilog). Check
   its port list against `caravel/macros/*.bb.v`.

4. **Harden `tessera_tc` as a macro.**

   ```sh
   python caravel/gen_config.py --sram-dir <macro dir> --die 2800x3400 --period 25 \
       > caravel/openlane/tessera_tc/config.json
   openlane caravel/openlane/tessera_tc/config.json
   ```

   The generated configuration is a starting point. Expect to tune the
   placement density, the macro halo and the power grid. If the design does
   not fit, the levers in order are: `SCRATCH_WORDS` 1024 → 256, `L1_SETS`
   16 → 0, fewer waves.

5. **Wrapper.** Clone `efabless/caravel_user_project`, put
   `caravel/user_project_wrapper.v` in place of the example wrapper, and point
   the wrapper configuration's `MACROS` entry at the hardened `tessera_tc`
   (GDS, LEF, netlist, SPEF, liberty). Harden the wrapper with the
   template's flow.

6. **Sign-off.** DRC (Magic and KLayout), LVS (Netgen), antenna, STA at all
   corners (ss/tt/ff), and the precheck from `caravel_user_project`
   (`make precheck`).

7. **Gate-level simulation.** Run `tb_tc` against the post-layout netlist
   with the SRAM vendor model, at least the directed tests.

8. **Submit** through whichever sky130 shuttle program is open at the time
   (Efabless chipIgnite was the usual route; check current availability).

## Address map (from the management SoC)

| Address | Register |
|---|---|
| `0x3000_0000` | CTRL: write `[0]` start, `[15:8]` waves; read `[0]` busy, `[1]` done |
| `0x3000_0004` | cycles of the last launch |
| `0x3000_0008` | instructions retired |
| `0x3000_000C` | L1 hits |
| `0x3000_0010` | ID `"TES1"` (`0x54455331`) |
| `0x3000_0014` | CONFIG: lanes, waves, quadrants, log2 memory words |
| `0x3010_0000` + 4i | instruction word i (write only) |
| `0x3020_0000` + 4i | global memory word i |
