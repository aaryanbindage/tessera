"""Build the TCU testbench and run directed and constrained-random tests.

Every test runs the RTL in Icarus Verilog and the TVX golden model on the same
program and memory image, then requires the two final memory images to match.
Directed tests additionally check results computed independently in Python.

Two hardware configurations:
    quad   one quadrant, 8 lanes, 4 waves, no L1               (fast)
    cu4    4 quadrants x 8 lanes x 3 waves, 16-line L1: arbitration, odd wave counts
    prod   production CU: 4 quadrants x 32 lanes x 12 waves      (slow)

    python tools/run_tests.py                          # both configs
    python tools/run_tests.py --config quad --random 500 --seed 2026
"""

import argparse
import os
import random
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(__file__))
import fp32  # noqa: E402
import tvx  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "build")
IMEM_DEPTH = 256
M32 = 0xFFFFFFFF
RTL = ["tcu_fpu.sv", "tcu_fma.sv", "tcu_fmau.sv", "tcu_valu.sv", "tcu_mxu.sv", "tcu_scratch.sv", "tcu_lsu.sv",
       "tcu_rrarb.sv", "tcu_core.sv", "tcu_memarb.sv", "tcu_l1.sv", "tcu_cu.sv",
       "tcu_sram.sv", "tcu_gmem.sv", "tessera_tc.sv"]

CONFIGS = {
    "quad": dict(LANES=8, NWAVES=4, NQUAD=1, SCRATCH_WORDS=1024, GMEM_WORDS=4096, L1_SETS=0,
                 random=40),
    "cu4": dict(LANES=8, NWAVES=3, NQUAD=4, SCRATCH_WORDS=4096, GMEM_WORDS=16384, L1_SETS=16,
                random=30),
    # test chip: everything driven through the Wishbone port (tb_tc)
    "tc": dict(LANES=8, NWAVES=4, NQUAD=1, SCRATCH_WORDS=1024, GMEM_WORDS=4096, L1_SETS=16,
               random=30, TB="tb_tc"),
    # the tapeout configuration: sized to fit the Caravel user area (caravel/README.md)
    "tc_tapeout": dict(LANES=8, NWAVES=4, NQUAD=1, SCRATCH_WORDS=256, GMEM_WORDS=4096, L1_SETS=0,
                       random=30, TB="tb_tc", DEFINES=["TESSERA_SKY130_SRAM"],
                       EXTRA=["caravel/macros/sky130_sram_2kbyte_1rw1r_32x512_8.sim.v"]),
    # same, with the global-memory banks as SkyWater 130 OpenRAM macro models
    "tc_sram": dict(LANES=8, NWAVES=4, NQUAD=1, SCRATCH_WORDS=1024, GMEM_WORDS=4096, L1_SETS=16,
                    random=10, TB="tb_tc", DEFINES=["TESSERA_SKY130_SRAM"],
                    EXTRA=["caravel/macros/sky130_sram_2kbyte_1rw1r_32x512_8.sim.v"]),
    "prod": dict(LANES=32, NWAVES=12, NQUAD=4, SCRATCH_WORDS=65536, GMEM_WORDS=262144,
                 L1_SETS=64, random=6),
}


class Cfg:
    def __init__(self, name, d):
        self.name = name
        self.L = d["LANES"]
        self.nwaves = d["NWAVES"]
        self.nquad = d["NQUAD"]
        self.W = d["NWAVES"] * d["NQUAD"]
        self.scratch = d["SCRATCH_WORDS"]
        self.gmem = d["GMEM_WORDS"]
        self.random = d["random"]
        self.tb = d.get("TB", "tb_tcu")
        self.defines = d.get("DEFINES", [])
        self.extra = d.get("EXTRA", [])
        self.params = {k: v for k, v in d.items() if k not in ("random", "TB", "DEFINES", "EXTRA")}


def find_tool(name):
    path = shutil.which(name)
    if path:
        return path
    guess = os.path.expanduser(os.path.join("~", "tools", "oss-cad-suite", "bin", name + ".exe"))
    if os.path.exists(guess):
        return guess
    sys.exit(f"cannot find {name}; install OSS CAD Suite or put it on PATH")


def build(cfg):
    os.makedirs(BUILD, exist_ok=True)
    out = os.path.join(BUILD, f"tb_{cfg.name}.vvp")
    srcs = ([os.path.join(ROOT, "rtl", f) for f in RTL] + [os.path.join(ROOT, f) for f in cfg.extra] +
            [os.path.join(ROOT, "tb", cfg.tb + ".sv")])
    params = [f"-P{cfg.tb}.{k}={v}" for k, v in cfg.params.items()] + [f"-D{d}" for d in cfg.defines]
    res = subprocess.run([find_tool("iverilog"), "-g2012", "-s", cfg.tb, "-I", os.path.join(ROOT, "rtl"),
                          "-o", out] + params + srcs, capture_output=True, text=True)
    if res.returncode:
        sys.exit("iverilog failed:\n" + res.stderr)
    return out


def pack_bytes(vals):
    word = 0
    for k, b in enumerate(vals):
        word |= (b & 0xFF) << (8 * k)
    return word


fp32_specials = [0x00000000, 0x80000000, 0x7F800000, 0xFF800000, 0x7FC00000, 0x3F800000,
                 0xBF800000, 0x00000001, 0x7F7FFFFF]


def rand_float(rng):
    k = rng.random()
    if k < 0.75:
        return (rng.getrandbits(1) << 31) | (rng.randint(100, 150) << 23) | rng.getrandbits(23)
    if k < 0.85:
        return rng.choice(fp32_specials)
    if k < 0.93:
        return (rng.getrandbits(1) << 31) | rng.getrandbits(23)          # subnormal
    return (rng.getrandbits(1) << 31) | (rng.randint(240, 254) << 23) | rng.getrandbits(23)


# ---------------------------------------------------------------------------- directed tests
# Each returns (asm, memory image, waves to launch, checker). Kernels read the
# lane count from the config so they run unchanged on both configurations.

def t_vadd(rng, c, waves=None):
    L, W = c.L, waves or c.W
    N = 8 * c.W * L
    a = [rng.getrandbits(32) for _ in range(N)]
    b = [rng.getrandbits(32) for _ in range(N)]
    asm = f"""
        sget s1, 0          # wave id
        li   s2, {L}
        smul s1, s1, s2     # first element = wave * lanes
        sget s3, 1
        smul s3, s3, s2     # stride = waves * lanes
        li   s4, {N}
    loop:
        vldg v1, [s1+0]
        vldg v2, [s1+{N}]
        vadd v3, v1, v2
        vstg v3, [s1+{2 * N}]
        sadd s1, s1, s3
        blt  s1, s4, loop
        halt
    """

    def check(out):
        return [f"C[{i}]" for i in range(N) if out[2 * N + i] != (a[i] + b[i]) & M32]
    return asm, a + b, W, check


def t_vadd_1wave(rng, c):
    return t_vadd(rng, c, waves=1)


def t_vadd_unrolled(rng, c):
    # One wave, unrolled 4x: eight loads in flight before the first add needs
    # its operands. Measures what the scoreboard buys a single wave.
    L = c.L
    N = 32 * L
    a = [rng.getrandbits(32) for _ in range(N)]
    b = [rng.getrandbits(32) for _ in range(N)]
    lines = [f"vldg v{1 + u}, [s1+{u * L}]" for u in range(4)]
    lines += [f"vldg v{5 + u}, [s1+{N + u * L}]" for u in range(4)]
    lines += [f"vadd v{9 + u}, v{1 + u}, v{5 + u}" for u in range(4)]
    lines += [f"vstg v{9 + u}, [s1+{2 * N + u * L}]" for u in range(4)]
    body = "\n".join("        " + ln for ln in lines)
    asm = f"""
        li   s1, 0
        li   s4, {N}
    loop:
{body}
        saddi s1, s1, {4 * L}
        blt  s1, s4, loop
        halt
    """

    def check(out):
        return [f"C[{i}]" for i in range(N) if out[2 * N + i] != (a[i] + b[i]) & M32]
    return asm, a + b, 1, check


def t_global_exchange(rng, c):
    # Wave w stores a vector to global memory, waits at the barrier, then loads
    # its neighbour's (usually in another quadrant). The barrier must not
    # release while a wave's stores are still in flight.
    L, W = c.L, c.W
    data = [rng.getrandbits(32) for _ in range(W * L)]
    asm = f"""
        sget s1, 0
        sget s2, 1
        li   s3, {L}
        smul s4, s1, s3
        vldg v1, [s4+0]
        vstg v1, [s4+{W * L}]   # publish
        bar
        saddi s7, s1, 1
        blt  s7, s2, nowrap
        li   s7, 0
    nowrap:
        smul s7, s7, s3
        vldg v2, [s7+{W * L}]   # neighbour's published vector
        vstg v2, [s4+{2 * W * L}]
        halt
    """

    def check(out):
        return [f"wave {w}" for w in range(W)
                for i in range(L) if out[2 * W * L + L * w + i] != data[L * ((w + 1) % W) + i]]
    return asm, data, W, check


def t_global_handoff(rng, c):
    # Only wave 1 publishes, after a few loads, so it is the last to reach the
    # barrier and its quadrant was the last granted the memory port. Wave 0
    # then reads the published data. If the barrier released while the store
    # was still queued, round-robin would send wave 0's load first.
    L, W = c.L, c.W
    data = [rng.getrandbits(32) for _ in range(L)]
    asm = f"""
        sget s1, 0
        li   s2, 1
        bne  s1, s2, sync
        vldg v3, [s0+{L}]
        vldg v3, [s0+{2 * L}]
        vldg v1, [s0+0]
        vstg v1, [s0+{4 * L}]   # publish, still queued when bar issues
    sync:
        bar
        bne  s1, s0, done
        vldg v2, [s0+{4 * L}]
        vstg v2, [s0+{5 * L}]
    done:
        halt
    """

    def check(out):
        return [f"lane {i}" for i in range(L) if out[5 * L + i] != data[i]]
    return asm, data + [0] * (2 * L), W, check


def t_inplace_update(rng, c):
    # Each wave repeatedly does x[i] = x[i] * 3 + i over its own slice, in
    # place, with a re-read before every update: read-after-write reuse for
    # the L1, including reads of lines that are being written.
    L, W = c.L, c.W
    S = 4 * L                      # words per wave
    ITER = 4
    x = [rng.getrandbits(32) for _ in range(W * S)]
    asm = f"""
        sget s1, 0
        li   s2, {S}
        smul s1, s1, s2            # slice base
        li   s3, 3
        li   s9, {ITER}
        li   s8, 0
    outer:
        li   s4, 0
    inner:
        sadd s5, s1, s4
        vldg v1, [s5+0]
        vmuls v1, v1, s3
        vlane v2
        vadd v1, v1, v2
        vstg v1, [s5+0]
        vldg v3, [s5+0]            # read back what was just written
        vsub v3, v3, v1
        vstg v3, [s5+{W * S}]      # must be zero
        saddi s4, s4, {L}
        blt  s4, s2, inner
        saddi s8, s8, 1
        blt  s8, s9, outer
        halt
    """

    def check(out):
        errs = []
        for w in range(W):
            for j in range(S):
                v = x[w * S + j]
                for _ in range(ITER):
                    v = (v * 3 + j % L) & M32
                if out[w * S + j] != v:
                    errs.append(f"x[{w * S + j}]")
                if out[W * S + w * S + j] != 0:
                    errs.append(f"readback[{w * S + j}]")
        return errs
    return asm, x, W, check


def t_store_race(rng, c):
    # load A (an L1 miss), store new data to A while that load is in flight,
    # then load A again: the second load must see the store. A fill from the
    # first load would hold pre-store data and must not land in the L1.
    L, W = c.L, c.W
    S = 2 * L
    old = [rng.getrandbits(32) for _ in range(W * S)]
    asm = f"""
        sget s1, 0
        li   s2, {S}
        smul s1, s1, s2
        vlane v2
        vadds v2, v2, s1           # new data: base + lane
        li   s4, 0
    loop:
        sadd s5, s1, s4
        vldg v1, [s5+0]            # miss, in flight...
        vstg v2, [s5+0]            # ...while this store is accepted
        vldg v3, [s5+0]            # must return v2
        vstg v3, [s5+{W * S}]
        vstg v1, [s5+{2 * W * S}]  # and the first load returns the old data
        saddi s4, s4, {L}
        blt  s4, s2, loop
        halt
    """

    def check(out):
        errs = []
        for w in range(W):
            for j in range(S):
                new = (w * S + j % L) & M32
                if out[W * S + w * S + j] != new:
                    errs.append(f"reload[{w * S + j}]")
                if out[2 * W * S + w * S + j] != old[w * S + j]:
                    errs.append(f"first load[{w * S + j}]")
        return errs
    return asm, old, W, check


def t_dot_barrier(rng, c):
    L, W = c.L, c.W
    N = 4 * W * L
    a = [rng.randint(-1000, 1000) & M32 for _ in range(N)]
    b = [rng.randint(-1000, 1000) & M32 for _ in range(N)]
    expect = sum(tvx._to_s32(x) * tvx._to_s32(y) for x, y in zip(a, b)) & M32
    asm = f"""
        sget s1, 0
        li   s2, {L}
        smul s5, s1, s2     # this wave's scratch slot
        smul s1, s1, s2
        sget s3, 1
        smul s7, s3, s2     # waves * lanes, also the reduction bound
        mov  s3, s7
        li   s4, {N}
        vbcast v3, s0
    loop:
        vldg v1, [s1+0]
        vldg v2, [s1+{N}]
        vmac v3, v1, v2
        sadd s1, s1, s3
        blt  s1, s4, loop
        vsts v3, [s5+0]
        bar                 # every partial sum is in scratch after this
        bne  s5, s0, done   # wave 0 reduces
        li   s6, 0
        vbcast v4, s0
    red:
        vlds v1, [s6+0]
        vadd v4, v4, v1
        saddi s6, s6, {L}
        blt  s6, s7, red
        vredsum s8, v4
        li   s9, {2 * N}
        sst  s8, [s9+0]
    done:
        halt
    """

    def check(out):
        return [] if out[2 * N] == expect else [f"dot {out[2 * N]:#x} != {expect:#x}"]
    return asm, a + b, W, check


def t_barrier_exchange(rng, c):
    # Wave w does extra global loads, publishes a vector to scratch slot w,
    # waits at the barrier, then reads its neighbour's slot. Releasing the
    # barrier early makes fast waves read slots that are not written yet.
    L, W = c.L, c.W
    data = [rng.getrandbits(32) for _ in range(W * L)]
    asm = f"""
        sget s1, 0
        sget s2, 1
        li   s3, {L}
        smul s4, s1, s3     # my slot / my data
        li   s5, 0
        li   s6, 7
        sand s6, s1, s6
        sadd s6, s6, s6     # 2 * (wave mod 8) delay loads
    delay:
        beq  s5, s6, ready
        vldg v9, [s4+0]
        saddi s5, s5, 1
        jmp  delay
    ready:
        vldg v1, [s4+0]
        vsts v1, [s4+0]
        bar
        saddi s7, s1, 1     # neighbour = (w + 1) mod waves
        blt  s7, s2, nowrap
        li   s7, 0
    nowrap:
        smul s7, s7, s3
        vlds v2, [s7+0]
        vstg v2, [s4+{W * L}]
        halt
    """

    def check(out):
        return [f"wave {w}" for w in range(W)
                for i in range(L) if out[W * L + L * w + i] != data[L * ((w + 1) % W) + i]]
    return asm, data, W, check


def t_matmul_mma(rng, c):
    # T independent problems C[4x4] = A[4x16] x B[16x4] (int8 in, int32 out),
    # one per 8-lane group of every wave; two MMA steps over k.
    L, W = c.L, c.W
    T = W * (L // 8)
    P = 8 * T
    A = [[[rng.randint(-128, 127) for _ in range(16)] for _ in range(4)] for _ in range(T)]
    B = [[[rng.randint(-128, 127) for _ in range(4)] for _ in range(16)] for _ in range(T)]
    mem = [0] * (4 * P)
    for t in range(T):
        for kb in range(2):
            for r in range(4):
                row = A[t][r][8 * kb:8 * kb + 8]
                mem[kb * P + 8 * t + 2 * r] = pack_bytes(row[:4])
                mem[kb * P + 8 * t + 2 * r + 1] = pack_bytes(row[4:])
            for col in range(4):
                bc = [B[t][8 * kb + k][col] for k in range(8)]
                mem[(2 + kb) * P + 8 * t + 2 * col] = pack_bytes(bc[:4])
                mem[(2 + kb) * P + 8 * t + 2 * col + 1] = pack_bytes(bc[4:])
    asm = f"""
        sget s1, 0
        li   s2, {L}
        smul s1, s1, s2
        vbcast v4, s0
        vbcast v5, s0
        vldg v1, [s1+0]          # A, k 0-7
        vldg v2, [s1+{2 * P}]    # B, k 0-7
        mma  v4, v1, v2
        vldg v1, [s1+{P}]        # A, k 8-15
        vldg v2, [s1+{3 * P}]    # B, k 8-15
        mma  v4, v1, v2
        vstg v4, [s1+{4 * P}]
        vstg v5, [s1+{5 * P}]
        halt
    """

    def check(out):
        errs = []
        for t in range(T):
            for r in range(4):
                for col in range(4):
                    exp = sum(A[t][r][k] * B[t][k][col] for k in range(16)) & M32
                    idx = (4 * P if r < 2 else 5 * P) + 8 * t + 4 * (r % 2) + col
                    if out[idx] != exp:
                        errs.append(f"problem {t} C[{r}][{col}]")
        return errs
    return asm, mem, W, check


def t_matmul_fp(rng, c, kind):
    # Per 8-lane group: C[4x4 fp32] = A[4xK] x B[Kx4] in a small float format,
    # as two chained MMAs over k (each an exact dot product, rounded once).
    # K = 8 for 16-bit, 16 for 8-bit and 32 for 4-bit elements.
    L, W = c.L, c.W
    T = W * (L // 8)
    P = 8 * T
    bits = fp32.elem_bits(kind)
    n = 64 // bits
    eb, fb, _ = fp32.FORMATS[kind]
    mid = (1 << (eb - 1)) - 1

    def e():
        if bits <= 8:
            return rng.getrandbits(bits) & ~(((1 << eb) - 1) << fb) | (rng.randint(0, 2 * mid) << fb)
        return (rng.getrandbits(1) << (bits - 1)) | (rng.randint(mid - 4, mid + 4) << fb) | rng.getrandbits(fb)
    A = [[[e() for _ in range(2 * n)] for _ in range(4)] for _ in range(T)]
    B = [[[e() for _ in range(4)] for _ in range(2 * n)] for _ in range(T)]

    def pack(xs):
        v = sum(x << (bits * i) for i, x in enumerate(xs))
        return [v & M32, v >> 32]
    mem = [0] * (4 * P)
    for t in range(T):
        for kb in range(2):
            for r in range(4):
                o = kb * P + 8 * t + 2 * r
                mem[o:o + 2] = pack(A[t][r][n * kb:n * kb + n])
            for col in range(4):
                o = (2 + kb) * P + 8 * t + 2 * col
                mem[o:o + 2] = pack([B[t][n * kb + k][col] for k in range(n)])
    sfx = {v: k[3:] for k, v in tvx.MMA_KINDS.items()}[kind]
    asm = f"""
        sget s1, 0
        li   s2, {L}
        smul s1, s1, s2
        vbcast v4, s0            # C = +0.0
        vbcast v5, s0
        vldg v1, [s1+0]
        vldg v2, [s1+{2 * P}]
        mma{sfx} v4, v1, v2      # first half of k
        vldg v1, [s1+{P}]
        vldg v2, [s1+{3 * P}]
        mma{sfx} v4, v1, v2      # second half of k
        vstg v4, [s1+{4 * P}]
        vstg v5, [s1+{5 * P}]
        halt
    """

    def check(out):
        errs = []
        for t in range(T):
            for r in range(4):
                for col in range(4):
                    acc = 0
                    for kb in range(2):
                        acc = fp32.dot_acc(A[t][r][n * kb:n * kb + n],
                                           [B[t][n * kb + k][col] for k in range(n)], acc, kind)
                    idx = (4 * P if r < 2 else 5 * P) + 8 * t + 4 * (r % 2) + col
                    if out[idx] != acc:
                        errs.append(f"problem {t} C[{r}][{col}]")
        return errs
    return asm, mem, W, check


def t_matmul_f16(rng, c):
    return t_matmul_fp(rng, c, fp32.FP16)


def t_matmul_bf16(rng, c):
    return t_matmul_fp(rng, c, fp32.BF16)


def t_matmul_fp8(rng, c):
    return t_matmul_fp(rng, c, rng.choice([fp32.E4M3, fp32.E5M2]))


def t_matmul_fp4(rng, c):
    return t_matmul_fp(rng, c, fp32.E2M1)


def t_relu_mask(rng, c):
    L, W = c.L, c.W
    N = 4 * W * L
    x = [rng.randint(-50, 50) & M32 for _ in range(N)]
    asm = f"""
        sget s12, 0
        li   s2, {L}
        smul s1, s12, s2
        sget s3, 1
        smul s3, s3, s2
        li   s4, {N}
        li   s13, 1
        li   s11, 0
    loop:
        maskall
        vldg v1, [s1+0]
        vbcast v2, s0
        vcmplt v1, v2       # mask = negative lanes
        vbcast v3, s13
        vredsum s10, v3     # count of negative lanes
        sadd s11, s11, s10
        vbcast v1, s0       # zero negative lanes only
        maskall
        vstg v1, [s1+{N}]
        sadd s1, s1, s3
        blt  s1, s4, loop
        sst  s11, [s12+{2 * N}]
        halt
    """

    def check(out):
        errs = [f"y[{i}]" for i in range(N)
                if out[N + i] != (x[i] if tvx._to_s32(x[i]) > 0 else 0)]
        if sum(out[2 * N + w] for w in range(W)) != sum(1 for v in x if tvx._to_s32(v) < 0):
            errs.append("negative count")
        return errs
    return asm, x, W, check


def t_scratch_rotation(rng, c):
    L, W = c.L, c.W
    S = 8 * L                # scratch and output window per wave
    O = W * S
    asm = f"""
        sget s1, 0
        li   s2, {S}
        smul s1, s1, s2     # per-wave base
        vlane v1
        vadds v1, v1, s1    # v1 = base + lane
        li   s3, 1000
        vadds v2, v1, s3
        vsts v1, [s1+3]     # unaligned: starts in bank 3
        vsts v2, [s1+{3 + L}]
        vlds v3, [s1+5]     # straddles both stores
        vlds v4, [s1+{L + 2}]
        vstg v3, [s1+{O}]
        vstg v4, [s1+{O + L}]
        vbcast v8, s0
        vsts v8, [s1+{4 * L}]
        vsts v8, [s1+{5 * L}]
        vlane v5
        li   s4, 4
        vbcast v6, s4
        vcmplt v5, v6       # lanes 0-3 only
        vsts v2, [s1+{4 * L + 3}]
        maskall
        vlds v7, [s1+{4 * L + 1}]
        vstg v7, [s1+{O + 2 * L}]
        halt
    """

    def check(out):
        errs = []
        for w in range(W):
            base = S * w
            sc = {}
            for i in range(L):
                sc[base + 3 + i] = base + i
                sc[base + 3 + L + i] = base + i + 1000
            for i in range(2 * L):
                sc[base + 4 * L + i] = 0
            for i in range(4):
                sc[base + 4 * L + 3 + i] = base + i + 1000
            for i in range(L):
                for k, addr in enumerate((base + 5 + i, base + L + 2 + i, base + 4 * L + 1 + i)):
                    if out[O + base + k * L + i] != sc[addr]:
                        errs.append(f"wave {w} vector {k} lane {i}")
        return errs
    return asm, [], W, check


def t_fp_kernel(rng, c):
    # y = a*x + y (FMA), int(x*x), and an FP-compare mask that zeroes x < 0.
    L, W = c.L, c.W
    N = 2 * W * L
    x = [rand_float(rng) for _ in range(N)]
    y = [rand_float(rng) for _ in range(N)]
    a_bits = rand_float(rng)
    asm = f"""
        sget s1, 0
        li   s2, {L}
        smul s1, s1, s2
        sget s3, 1
        smul s3, s3, s2
        li   s4, {N}
        li   s5, {a_bits}
        vbcast v6, s5
        vbcast v7, s0
    loop:
        maskall
        vldg v1, [s1+0]
        vldg v2, [s1+{N}]
        vfma v2, v6, v1     # y = a * x + y
        vstg v2, [s1+{2 * N}]
        vfmul v3, v1, v1
        vcvtfi v3, v3
        vstg v3, [s1+{3 * N}]
        vfcmplt v1, v7      # mask = x < 0
        vbcast v1, s0
        maskall
        vstg v1, [s1+{4 * N}]
        sadd s1, s1, s3
        blt  s1, s4, loop
        halt
    """

    def check(out):
        errs = []
        for i in range(N):
            if out[2 * N + i] != fp32.fma(a_bits, x[i], y[i]):
                errs.append(f"fma[{i}]")
            if out[3 * N + i] != fp32.cvt_fi(fp32.fmul(x[i], x[i])):
                errs.append(f"sq[{i}]")
            if out[4 * N + i] != (0 if fp32.fcmplt(x[i], 0) else x[i]):
                errs.append(f"relu[{i}]")
        return errs
    return asm, x + y, W, check


DIRECTED = [
    ("vadd", t_vadd),
    ("vadd_1wave", t_vadd_1wave),
    ("vadd_unrolled", t_vadd_unrolled),
    ("dot_barrier", t_dot_barrier),
    ("global_exchange", t_global_exchange),
    ("global_handoff", t_global_handoff),
    ("inplace_update", t_inplace_update),
    ("store_race", t_store_race),
    ("barrier_exchange", t_barrier_exchange),
    ("matmul_mma", t_matmul_mma),
    ("matmul_f16", t_matmul_f16),
    ("matmul_bf16", t_matmul_bf16),
    ("matmul_fp8", t_matmul_fp8),
    ("matmul_fp4", t_matmul_fp4),
    ("relu_mask", t_relu_mask),
    ("scratch_rotation", t_scratch_rotation),
    ("fp_kernel", t_fp_kernel),
]


# Slow-memory variants of these tests refuse most memory requests, to open
# reordering windows between quadrants (percent of cycles not ready).
HEAVY_STALL = {"global_exchange": 90, "global_handoff": 90, "store_race": 60}
# The ordering race these open is timing-dependent; repeat with new seeds.
REPEAT_SLOW = {"global_handoff": 16}


# ---------------------------------------------------------------------------- random tests

SSS = ["sadd", "ssub", "smul", "sand", "sor", "sxor", "sshl", "sshr"]
VVV = ["vadd", "vsub", "vmul", "vand", "vor", "vxor", "vshl", "vshr", "vsra",
       "vmin", "vmax", "vmac", "vdp4"]
FVV = ["vfadd", "vfsub", "vfmul", "vfma", "vfmin", "vfmax"]


def random_program(rng, c, nwaves, body_len=110):
    """A random kernel with forward branches and barriers.

    s14/s15 hold the per-wave base and are never written by the body. Each wave
    owns input [base, base+32L), scratch [base, base+8L) and a global store
    window, so waves never race.
    """
    L = c.L
    R = 32 * L                       # per-wave region
    IN = nwaves * R                  # start of the store windows
    OUT = 2 * nwaves * R             # start of the register dumps
    r = lambda lo=1, hi=13: rng.randint(lo, hi)  # noqa: E731
    lines = ["sget s15, 0", f"li s14, {R}", "smul s15, s15, s14", "vbcast v14, s0"]
    lines += [f"vsts v14, [s15+{L * i}]" for i in range(8)]
    lines += [f"vldg v{i}, [s15+{L * i}]" for i in range(1, 14)]
    lines += [f"sld s{i}, [s15+{16 * L + i}]" for i in range(1, 14)]

    body, pending = [], []
    for n in range(body_len):
        for lbl in [p for p in pending if p[1] == n]:
            body.append(f"{lbl[0]}:")
        pending = [p for p in pending if p[1] != n]
        k = rng.random()
        if k < 0.16:
            body.append(f"{rng.choice(SSS)} s{r()}, s{r(0)}, s{r(0)}")
        elif k < 0.20:
            body.append(f"saddi s{r()}, s{r(0)}, {rng.randint(-(1 << 17), (1 << 17) - 1)}")
        elif k < 0.22:
            body.append(f"slui s{r()}, {rng.randint(0, (1 << 18) - 1)}")
        elif k < 0.24:
            body.append(f"sget s{r()}, {rng.choice([0, 1, 2, 3, 5])}")
        elif k < 0.42:
            body.append(f"{rng.choice(VVV)} v{r()}, v{r()}, v{r()}")
        elif k < 0.52:
            body.append(f"{rng.choice(FVV)} v{r()}, v{r()}, v{r()}")
        elif k < 0.54:
            body.append(f"{rng.choice(['vcvtif', 'vcvtfi'])} v{r()}, v{r()}")
        elif k < 0.58:
            body.append(f"{rng.choice(['vadds', 'vmuls'])} v{r()}, v{r()}, s{r(0)}")
        elif k < 0.60:
            body.append(f"vbcast v{r()}, s{r(0)}")
        elif k < 0.61:
            body.append(f"vlane v{r()}")
        elif k < 0.63:
            body.append(f"vredsum s{r()}, v{r()}")
        elif k < 0.68:
            body.append(rng.choice([f"vcmplt v{r()}, v{r()}", f"vcmpeq v{r()}, v{r()}",
                                    f"vfcmplt v{r()}, v{r()}", f"vfcmpeq v{r()}, v{r()}",
                                    "maskall", "masknot"]))
        elif k < 0.72:
            mn = rng.choice(["mma"] + list(tvx.MMA_KINDS))
            body.append(f"{mn} v{rng.choice(range(2, 13, 2))}, v{r()}, v{r()}")
        elif k < 0.77:
            body.append(f"vsts v{r()}, [s15+{rng.randint(0, 7 * L)}]")
        elif k < 0.82:
            body.append(f"vlds v{r()}, [s15+{rng.randint(0, 7 * L)}]")
        elif k < 0.86:
            # loads come from the input region or (read-after-write) the store window
            src = rng.randint(0, 17 * L) if rng.random() < 0.6 else IN + rng.randint(0, 24 * L)
            body.append(f"vldg v{r()}, [s15+{src}]")
        elif k < 0.88:
            src = rng.randint(0, 17 * L) if rng.random() < 0.6 else IN + rng.randint(0, 24 * L)
            body.append(f"sld s{r()}, [s15+{src}]")
        elif k < 0.92:
            body.append(f"vstg v{r()}, [s15+{IN + rng.randint(0, 24 * L)}]")
        elif k < 0.93:
            body.append(f"sst s{r(0)}, [s15+{IN + rng.randint(0, 24 * L)}]")
        elif k < 0.94:
            body.append("bar")
        else:
            lbl = f"L{n}"
            body.append(f"{rng.choice(['beq', 'bne', 'blt'])} s{r(0)}, s{r(0)}, {lbl}")
            pending.append((lbl, n + rng.randint(1, 6)))
    body += [f"{p[0]}:" for p in pending]

    lines += body + ["maskall"]
    lines += [f"vstg v{i}, [s15+{OUT + L * i}]" for i in range(1, 14)]
    lines += [f"sst s{i}, [s15+{OUT + 16 * L + i}]" for i in range(1, 14)]
    lines += ["halt"]
    return "\n".join(lines), IN


def random_input(rng, n):
    # Mostly random bits, plus some ordinary floats so FP ops see useful values.
    return [rand_float(rng) if rng.random() < 0.3 else rng.getrandbits(32) for _ in range(n)]


# ---------------------------------------------------------------------------- runner

def run_one(vvp, c, name, asm, mem_init, nwaves, rng, lat=3, jitter=0, check=None, stall=0):
    words = tvx.assemble(asm)
    if len(words) > IMEM_DEPTH:
        raise tvx.AsmError(f"program is {len(words)} words, imem holds {IMEM_DEPTH}")
    mem = list(mem_init) + [0] * (c.gmem - len(mem_init))
    d = os.path.join(BUILD, "tests", c.name, name)
    os.makedirs(d, exist_ok=True)
    prog_f, min_f, mout_f = (os.path.join(d, f) for f in ("prog.hex", "mem_in.hex", "mem_out.hex"))
    tvx.write_hex(prog_f, words, IMEM_DEPTH)
    tvx.write_hex(min_f, mem, c.gmem)
    with open(os.path.join(d, "prog.s"), "w") as f:
        f.write(asm)

    res = subprocess.run([find_tool("vvp"), "-n", vvp, f"+prog={prog_f}", f"+mem_in={min_f}",
                          f"+mem_out={mout_f}", f"+waves={nwaves}", f"+lat={lat}",
                          f"+jitter={jitter}", f"+stall={stall}", f"+seed={rng.randint(1, 1 << 30)}",
                          "+maxcycles=2000000"],
                         capture_output=True, text=True)
    log = res.stdout + res.stderr
    m = re.search(r"TCU_RESULT cycles=(\d+) instret=(\d+) l1_hits=(\d+)", log)
    if "TCU_ERROR" in log:
        return False, log[log.index("TCU_ERROR"):][:200], 0, 0, 0
    if "TCU_TIMEOUT" in log or not m:
        return False, "timeout or no result: " + log[-300:], 0, 0, 0
    cycles, instret, hits = int(m.group(1)), int(m.group(2)), int(m.group(3))

    rtl = tvx.read_hex(mout_f)
    model = tvx.TCUModel(words, mem, nwaves, lanes=c.L, scratch_words=c.scratch, nquad=c.nquad)
    ref = model.run()
    errs = []
    if None in rtl:
        errs.append(f"X/Z in RTL memory at word {rtl.index(None)}")
    diff = [i for i in range(c.gmem) if rtl[i] != ref[i]]
    if diff:
        i = diff[0]
        errs.append(f"{len(diff)} words differ from model, first at {i}: "
                    f"rtl={rtl[i] if rtl[i] is None else hex(rtl[i])} model={ref[i]:#x}")
    if model.instret != instret:
        errs.append(f"instret rtl={instret} model={model.instret}")
    if check and not errs:
        bad = check(rtl)
        if bad:
            errs.append(f"{len(bad)} wrong results, e.g. {bad[:3]}")
    return not errs, "; ".join(errs), cycles, instret, hits


def run_config(c, n_random, rng):
    vvp = build(c)
    results = []
    print(f"\n== {c.name}: {c.nquad} quadrant(s) x {c.L} lanes x {c.nwaves} waves "
          f"({c.nquad * c.L} lanes, {c.W} waves per CU)")
    print(f"{'test':<26}{'waves':>6}{'cycles':>9}{'instr':>9}{'IPC':>7}{'L1 hits':>9}  result")
    for name, fn in DIRECTED:
        for lat, jit, stall in ((3, 0, 0), (20, 15, HEAVY_STALL.get(name, 40))):
            asm, mem, nw, check = fn(random.Random(rng.random()), c)
            tag = name + ("" if jit == 0 else "_slowmem")
            ok, msg, cyc, ins, hits = run_one(vvp, c, tag, asm, mem, nw, rng, lat, jit, check, stall)
            for _ in range(REPEAT_SLOW.get(name, 1) - 1 if jit else 0):
                if not ok:
                    break
                asm, mem, nw, check = fn(random.Random(rng.random()), c)
                ok, msg, _, _, _ = run_one(vvp, c, tag, asm, mem, nw, rng, rng.randint(1, 30),
                                        rng.randint(0, 20), check, stall)
            results.append(ok)
            ipc = f"{ins / cyc:.2f}" if cyc else "-"
            print(f"{tag:<26}{nw:>6}{cyc:>9}{ins:>9}{ipc:>7}{hits:>9}  {'PASS' if ok else 'FAIL ' + msg}",
                  flush=True)

    fails = 0
    for i in range(n_random):
        nw = rng.randint(1, c.W)
        asm, in_words = random_program(rng, c, nw)
        ok, msg, cyc, ins, _ = run_one(vvp, c, f"random_{i}", asm, random_input(rng, in_words), nw,
                                    rng, lat=rng.randint(1, 12), jitter=rng.randint(0, 10),
                                    stall=rng.choice([0, 0, 20, 50]))
        results.append(ok)
        if not ok:
            fails += 1
            print(f"{'random_' + str(i):<26}{nw:>6}{cyc:>9}{ins:>9}{'':>7}  FAIL {msg}", flush=True)
    if n_random:
        print(f"{'random x' + str(n_random):<26}{'1-' + str(c.W):>6}{'':>9}{'':>9}{'':>7}  "
              f"{n_random - fails}/{n_random} PASS")
    return results


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", choices=list(CONFIGS) + ["all"], default="all")
    ap.add_argument("--random", type=int, default=None,
                    help="random programs per config (default: quad 40, prod 6)")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--build-dir", help="build directory (default build/); separate ones let runs go in parallel")
    args = ap.parse_args()
    if args.build_dir:
        global BUILD
        BUILD = os.path.abspath(args.build_dir)

    rng = random.Random(args.seed)
    results = []
    for name in (CONFIGS if args.config == "all" else [args.config]):
        c = Cfg(name, CONFIGS[name])
        results += run_config(c, c.random if args.random is None else args.random, rng)

    passed = sum(results)
    print(f"\n{passed}/{len(results)} tests passed")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
