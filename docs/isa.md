# TVX: Tessera Vector ISA

TVX is the instruction set of the Tessera Compute Unit (TCU), the block that is
replicated to build the Matrix Sea. `tools/tvx.py` is the executable version of
this document: its `TCUModel` is the golden model every RTL test is checked
against.

## Execution model

- A kernel launch starts `num_waves` waves (1 to `NWAVES`) at `pc = 0`. All
  waves run the same program and tell themselves apart with `sget`.
- Each wave has 16 scalar registers `s0`–`s15` (32-bit), 16 vector registers
  `v0`–`v15` (`LANES` × 32-bit, `LANES = 8` in the RTL), a lane mask and a pc.
- `s0` always reads 0; writes to it are discarded.
- At launch the lane mask is all ones. All other register contents are
  **undefined**. Zero a vector with `vbcast vN, s0`, not `vxor vN, vN, vN`.
- A wave ends at `halt`. The launch completes when every wave has halted and
  all memory traffic has drained.

## Memory

| Space | Size (RTL) | Instructions | Notes |
|---|---|---|---|
| Instruction memory | 256 words | loaded by the host | shared by all waves |
| Tile scratch | 1,024 words | `vlds`, `vsts` | shared by all waves on the CU, one-cycle access at any alignment |
| Global memory | 32-bit word addresses | `sld`, `sst`, `vldg`, `vstg` | through the load/store unit |

Addresses are in 32-bit words. Vector accesses are unit-stride: lane `i`
touches address `base + i`.

**Ordering.** Accesses from one wave complete in program order. There is no
ordering between waves except `bar`: when a wave passes `bar`, every scratch
and global access issued before the barrier by every active wave has
completed.

## Masking

Vector instructions that write a vector register (`vadd` … `vdp4`, `vbcast`,
`vlane`, `vlds`, `vldg`) only write lanes whose mask bit is 1. `vsts` and
`vstg` only store active lanes. `vredsum` only sums active lanes. `mma` ignores
the mask.

`vcmplt` and `vcmpeq` replace the mask. `maskall` sets it to all ones and
`masknot` inverts it.

## Encoding

All instructions are 32 bits.

```
 31      26 25   22 21   18 17   14 13                   0
+----------+-------+-------+-------+----------------------+
|  opcode  |  rd   |  ra   |  rb   |        imm14         |   R / branch
+----------+-------+-------+-------+----------------------+
|  opcode  |  rd   |  ra   |            imm18             |   I
+----------+-------+-------+------------------------------+
```

Immediates are sign-extended, except `slui`, which zero-extends. Branch and
jump offsets are in instructions, relative to the branch itself.

## Instructions

### Scalar

| Op | Hex | Syntax | Operation |
|---|---|---|---|
| nop | 00 | `nop` | |
| halt | 01 | `halt` | end this wave |
| sadd | 02 | `sadd sd, sa, sb` | sd = sa + sb |
| ssub | 03 | `ssub sd, sa, sb` | sd = sa − sb |
| smul | 04 | `smul sd, sa, sb` | sd = low 32 bits of sa × sb |
| sand / sor / sxor | 05–07 | `sand sd, sa, sb` | bitwise |
| sshl / sshr | 08–09 | `sshl sd, sa, sb` | shift by sb[4:0], logical |
| saddi | 0A | `saddi sd, sa, imm` | sd = sa + imm18 |
| slui | 0B | `slui sd, imm` | sd = imm18 << 14 |
| beq / bne / blt | 0C–0E | `beq sa, sb, label` | branch if equal / not equal / signed less-than |
| jmp | 0F | `jmp label` | pc += imm18 |
| sget | 10 | `sget sd, sel` | 0 wave id (CU-wide), 1 waves launched, 2 lanes, 3 CU id, 4 cycle counter, 5 quadrant id |
| sld | 11 | `sld sd, [sa+imm]` | sd = global[sa + imm] |
| sst | 12 | `sst sd, [sa+imm]` | global[sa + imm] = sd |

### Vector

| Op | Hex | Syntax | Operation per active lane i |
|---|---|---|---|
| vadd / vsub / vmul | 20–22 | `vadd vd, va, vb` | vd = va ∘ vb (mul keeps low 32 bits) |
| vand / vor / vxor | 23–25 | `vand vd, va, vb` | bitwise |
| vshl / vshr / vsra | 26, 27, 35 | `vshl vd, va, vb` | shift by vb[4:0]; vsra is arithmetic |
| vmin / vmax | 28–29 | `vmin vd, va, vb` | signed |
| vadds / vmuls | 2A–2B | `vadds vd, va, sb` | vd = va ∘ sb |
| vbcast | 2C | `vbcast vd, sa` | vd = sa |
| vlane | 2D | `vlane vd` | vd = i |
| vmac | 2E | `vmac vd, va, vb` | vd += va × vb |
| vdp4 | 2F | `vdp4 vd, va, vb` | vd += Σ₄ int8(va) × int8(vb) |
| vredsum | 30 | `vredsum sd, va` | sd = Σ active lanes of va |
| vcmplt / vcmpeq | 31–32 | `vcmplt va, vb` | mask = va < vb (signed) / va == vb |
| maskall / masknot | 33–34 | `maskall` | mask = all ones / ~mask |

### Vector floating point

IEEE-754 binary32, round to nearest even, subnormals supported (no flush to
zero), and every NaN result is the default NaN `0x7FC00000`. There are no
exception flags.

| Op | Hex | Syntax | Operation per active lane i |
|---|---|---|---|
| vfadd / vfsub / vfmul | 14–16 | `vfadd vd, va, vb` | vd = va ∘ vb, exactly rounded |
| vfma | 17 | `vfma vd, va, vb` | vd = va × vb + vd with a single rounding |
| vfmin / vfmax | 18–19 | `vfmin vd, va, vb` | NaN if either is NaN; −0 < +0 |
| vfcmplt / vfcmpeq | 1A–1B | `vfcmplt va, vb` | mask = va < vb / va == vb; false on NaN; +0 == −0 |
| vcvtif | 1C | `vcvtif vd, va` | int32 → float, rounded |
| vcvtfi | 1D | `vcvtfi vd, va` | float → int32, truncated; saturates; NaN → 0 |

### Memory, matrix, sync

| Op | Hex | Syntax | Operation |
|---|---|---|---|
| vlds / vsts | 38–39 | `vlds vd, [sa+imm]` | scratch load / store, unit stride |
| vldg / vstg | 3A–3B | `vldg vd, [sa+imm]` | global load / store, unit stride |
| mma | 3D | `mma vd, va, vb` | {vd+1, vd} += A × B, see below |
| bar | 3E | `bar` | wait until this wave's loads, stores, FMAs and MMAs have completed and every active wave reaches a barrier |

### mma

`mma vd, va, vb` multiplies a 4×8 int8 matrix by an 8×4 int8 matrix and
accumulates into a 4×4 int32 matrix held in two registers. `vd` must be even.

- **A** (`va`): row r is lanes 2r and 2r+1; byte k of the row is byte k mod 4 of lane 2r + k/4.
- **B** (`vb`): column c is lanes 2c and 2c+1, same byte order. B is stored column-major so both operands stream the same way.
- **C** (`vd`, `vd+1`): element (r, c) is word 4r + c of the 16-word pair, so `vd` holds rows 0–1 and `vd+1` rows 2–3.

Larger products are tiled: an 8×16 by 16×8 product is four output tiles of two
`mma` steps each (see `t_matmul_mma` in `tools/run_tests.py`).

With more than 8 lanes, each 8-lane group of the registers is an independent
`mma` problem, so a 32-lane quadrant does four per instruction.

### mma.e4m3 / mma.e5m2 / mma.e2m1

Same as `mma.f16` but with 8-bit (bits [2:0] = 3, 4) or 4-bit (5) elements:
A is 4×8 (FP8) or 4×16 (FP4), B is 8×4 or 16×4, packed little-endian in the
same 64-bit row and column slices. OCP encodings: E4M3 (bias 7, max 448, no
infinities, S.1111.111 is NaN), E5M2 (bias 15, IEEE-style infinities and
NaNs), E2M1 (bias 1, max 6, all finite). Accumulation is exact into FP32 with
one rounding, as for FP16.

### mma.f16 / mma.bf16

`mma.f16 vd, va, vb` and `mma.bf16 vd, va, vb` (same opcode, instruction bits
[1:0] = 1 or 2) compute C[4×4 fp32] = C + A[4×4] × B[4×4] with 16-bit inputs.
Row r of A and column c of B are still lanes 2r, 2r+1 and 2c, 2c+1; element k
is halfword k of that 64-bit slice. C has the same layout as integer `mma`.

Each output is an exact dot product with a single rounding:
`round_fp32(C[r][c] + Σₖ A[r][k] × B[k][c])`, round to nearest even, with
subnormal inputs and results. A NaN input, inf × 0 or infinities of both signs
give the default NaN; an exact zero sum is +0. Results do not depend on
summation order.


## Pseudo-instructions

| Pseudo | Expands to |
|---|---|
| `li sd, value` | `saddi sd, s0, value` if it fits in 18 signed bits, else `slui` + `saddi` |
| `mov sd, sa` | `sadd sd, sa, s0` |
| `vmov vd, va` | `vor vd, va, va` |
