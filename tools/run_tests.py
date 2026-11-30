"""Build the TCU testbench and run directed and constrained-random tests.

Every test runs the RTL in Icarus Verilog and the TVX golden model on the same
program and memory image, then requires the two final memory images to match.
Directed tests additionally check results computed independently in Python.

    python tools/run_tests.py                 # directed + 40 random programs
    python tools/run_tests.py --random 200 --seed 7
"""

import argparse
import os
import random
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(__file__))
import tvx  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "build")
GMEM_WORDS = 4096
IMEM_DEPTH = 256
M32 = 0xFFFFFFFF
RTL = ["tcu_valu.sv", "tcu_mxu.sv", "tcu_scratch.sv", "tcu_lsu.sv", "tcu_core.sv"]


def find_tool(name):
    path = shutil.which(name)
    if path:
        return path
    guess = os.path.expanduser(os.path.join("~", "tools", "oss-cad-suite", "bin", name + ".exe"))
    if os.path.exists(guess):
        return guess
    sys.exit(f"cannot find {name}; install OSS CAD Suite or put it on PATH")


def build():
    os.makedirs(BUILD, exist_ok=True)
    out = os.path.join(BUILD, "tb.vvp")
    srcs = [os.path.join(ROOT, "rtl", f) for f in RTL] + [os.path.join(ROOT, "tb", "tb_tcu.sv")]
    res = subprocess.run([find_tool("iverilog"), "-g2012", "-I", os.path.join(ROOT, "rtl"),
                          "-o", out] + srcs, capture_output=True, text=True)
    if res.returncode:
        sys.exit("iverilog failed:\n" + res.stderr)
    return out


def s8(x):
    x &= 0xFF
    return x - 256 if x > 127 else x


def pack_bytes(vals):
    word = 0
    for k, b in enumerate(vals):
        word |= (b & 0xFF) << (8 * k)
    return word


# ---------------------------------------------------------------------------- directed tests

def t_vadd(rng):
    a = [rng.getrandbits(32) for _ in range(256)]
    b = [rng.getrandbits(32) for _ in range(256)]
    mem = a + b
    asm = """
        sget s1, 0          # wave id
        li   s2, 8
        smul s1, s1, s2     # first element = wave * 8
        sget s3, 1
        smul s3, s3, s2     # stride = waves * 8
        li   s4, 256
    loop:
        vldg v1, [s1+0]
        vldg v2, [s1+256]
        vadd v3, v1, v2
        vstg v3, [s1+512]
        sadd s1, s1, s3
        blt  s1, s4, loop
        halt
    """

    def check(out):
        return [f"C[{i}]" for i in range(256) if out[512 + i] != (a[i] + b[i]) & M32]
    return asm, mem, 4, check


def t_dot_barrier(rng):
    a = [rng.randint(-1000, 1000) & M32 for _ in range(256)]
    b = [rng.randint(-1000, 1000) & M32 for _ in range(256)]
    expect = sum(tvx._to_s32(x) * tvx._to_s32(y) for x, y in zip(a, b)) & M32
    asm = """
        sget s1, 0
        li   s2, 8
        smul s5, s1, s2     # this wave's scratch slot
        smul s1, s1, s2
        sget s3, 1
        smul s7, s3, s2     # waves * 8, also the reduction bound
        mov  s3, s7
        li   s4, 256
        vbcast v3, s0
    loop:
        vldg v1, [s1+0]
        vldg v2, [s1+256]
        vmac v3, v1, v2
        sadd s1, s1, s3
        blt  s1, s4, loop
        vsts v3, [s5+0]
        bar                 # all partial sums are in scratch after this
        bne  s5, s0, done   # wave 0 reduces
        li   s6, 0
        vbcast v4, s0
    red:
        vlds v1, [s6+0]
        vadd v4, v4, v1
        saddi s6, s6, 8
        blt  s6, s7, red
        vredsum s8, v4
        li   s9, 1024
        sst  s8, [s9+0]
    done:
        halt
    """

    def check(out):
        return [] if out[1024] == expect else [f"dot {out[1024]:#x} != {expect:#x}"]
    return asm, a + b, 4, check


def t_matmul_mma(rng):
    # C[8x8] = A[8x16] x B[16x8], int8 inputs, int32 outputs. Wave w owns the
    # 4x4 output block (w >> 1, w & 1) and runs two MMAs over k.
    A = [[rng.randint(-128, 127) for _ in range(16)] for _ in range(8)]
    B = [[rng.randint(-128, 127) for _ in range(8)] for _ in range(16)]
    mem = [0] * 128
    for rb in range(2):
        for kb in range(2):
            base = (rb * 2 + kb) * 8
            for r in range(4):
                row = [A[rb * 4 + r][kb * 8 + k] for k in range(8)]
                mem[base + 2 * r] = pack_bytes(row[:4])
                mem[base + 2 * r + 1] = pack_bytes(row[4:])
    for cb in range(2):
        for kb in range(2):
            base = 64 + (cb * 2 + kb) * 8
            for c in range(4):
                col = [B[kb * 8 + k][cb * 4 + c] for k in range(8)]
                mem[base + 2 * c] = pack_bytes(col[:4])
                mem[base + 2 * c + 1] = pack_bytes(col[4:])
    asm = """
        sget s1, 0
        li   s2, 1
        sshr s3, s1, s2     # row block
        sand s4, s1, s2     # column block
        li   s5, 16
        smul s3, s3, s5
        smul s4, s4, s5
        smul s6, s1, s5     # output offset
        vbcast v4, s0
        vbcast v5, s0
        vldg v1, [s3+0]     # A tile, k 0-7
        vldg v2, [s4+64]    # B tile, k 0-7
        mma  v4, v1, v2
        vldg v1, [s3+8]     # k 8-15
        vldg v2, [s4+72]
        mma  v4, v1, v2
        vstg v4, [s6+128]
        vstg v5, [s6+136]
        halt
    """

    def check(out):
        errs = []
        for w in range(4):
            rb, cb = w >> 1, w & 1
            for r in range(4):
                for c in range(4):
                    i, j = rb * 4 + r, cb * 4 + c
                    exp = sum(A[i][k] * B[k][j] for k in range(16)) & M32
                    got = out[128 + w * 16 + r * 4 + c]
                    if got != exp:
                        errs.append(f"C[{i}][{j}] {got:#x} != {exp:#x}")
        return errs
    return asm, mem, 4, check


def t_relu_mask(rng):
    x = [rng.randint(-50, 50) & M32 for _ in range(128)]
    asm = """
        sget s12, 0
        li   s2, 8
        smul s1, s12, s2
        sget s3, 1
        smul s3, s3, s2
        li   s4, 128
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
        vstg v1, [s1+512]
        sadd s1, s1, s3
        blt  s1, s4, loop
        sst  s11, [s12+1024]
        halt
    """

    def check(out):
        errs = [f"y[{i}]" for i in range(128)
                if out[512 + i] != (x[i] if tvx._to_s32(x[i]) > 0 else 0)]
        total = sum(out[1024 + w] for w in range(4))
        if total != sum(1 for v in x if tvx._to_s32(v) < 0):
            errs.append("negative count")
        return errs
    return asm, x, 4, check


def t_scratch_rotation(rng):
    asm = """
        sget s1, 0
        li   s2, 64
        smul s1, s1, s2     # per-wave scratch base
        vlane v1
        vadds v1, v1, s1    # v1 = base + lane
        li   s3, 1000
        vadds v2, v1, s3
        vsts v1, [s1+3]     # unaligned: starts in bank 3
        vsts v2, [s1+11]
        vlds v3, [s1+5]     # straddles both stores
        vlds v4, [s1+10]
        vstg v3, [s1+2048]
        vstg v4, [s1+2056]
        vbcast v8, s0
        vsts v8, [s1+32]
        vsts v8, [s1+40]
        vlane v5
        li   s4, 4
        vbcast v6, s4
        vcmplt v5, v6       # lanes 0-3 only
        vsts v2, [s1+35]
        maskall
        vlds v7, [s1+33]
        vstg v7, [s1+2064]
        halt
    """

    def check(out):
        errs = []
        for w in range(4):
            base = 64 * w
            sc = {}
            for i in range(8):
                sc[base + 3 + i] = base + i
                sc[base + 11 + i] = base + i + 1000
            exp3 = [sc[base + 5 + i] for i in range(8)]
            exp4 = [sc[base + 10 + i] for i in range(8)]
            exp7 = [0, 0, base + 1000, base + 1001, base + 1002, base + 1003, 0, 0]
            for i in range(8):
                if out[2048 + base + i] != exp3[i]:
                    errs.append(f"w{w} v3[{i}]")
                if out[2056 + base + i] != exp4[i]:
                    errs.append(f"w{w} v4[{i}]")
                if out[2064 + base + i] != exp7[i]:
                    errs.append(f"w{w} v7[{i}]")
        return errs
    return asm, [], 4, check


def t_single_wave(rng):
    # Same kernel as vadd but one wave: exercises back-to-back issue from one
    # wave and confirms the pipeline drains correctly.
    asm, mem, _, check = t_vadd(rng)
    return asm, mem, 1, check


def t_barrier_exchange(rng):
    # Wave w does 4*w extra global loads, publishes a vector to scratch slot w,
    # waits at the barrier, then reads its neighbour's slot. Releasing the
    # barrier early makes fast waves read slots that are not written yet.
    data = [rng.getrandbits(32) for _ in range(32)]
    asm = """
        sget s1, 0
        sget s2, 1
        li   s3, 8
        smul s4, s1, s3     # my slot / my data
        li   s5, 0
        li   s6, 4
        smul s6, s6, s1     # delay loads for this wave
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
        vstg v2, [s4+512]
        halt
    """

    def check(out):
        return [f"wave {w}" for w in range(4)
                for i in range(8) if out[512 + 8 * w + i] != data[8 * ((w + 1) % 4) + i]]
    return asm, data, 4, check


DIRECTED = [
    ("vadd", t_vadd),
    ("vadd_1wave", t_single_wave),
    ("dot_barrier", t_dot_barrier),
    ("barrier_exchange", t_barrier_exchange),
    ("matmul_mma", t_matmul_mma),
    ("relu_mask", t_relu_mask),
    ("scratch_rotation", t_scratch_rotation),
]


# ---------------------------------------------------------------------------- random tests

SSS = ["sadd", "ssub", "smul", "sand", "sor", "sxor", "sshl", "sshr"]
VVV = ["vadd", "vsub", "vmul", "vand", "vor", "vxor", "vshl", "vshr", "vsra",
       "vmin", "vmax", "vmac", "vdp4"]


def random_program(rng, body_len=110):
    """A random straight-line kernel with forward branches.

    s14/s15 hold the per-wave base and are never written by the body. Each wave
    owns input [base, base+256), scratch [base, base+64) and a global store
    window at 1024+base, so waves never race.
    """
    r = lambda lo=1, hi=13: rng.randint(lo, hi)  # noqa: E731
    lines = ["sget s15, 0", "li s14, 256", "smul s15, s15, s14", "vbcast v14, s0"]
    lines += [f"vsts v14, [s15+{8 * i}]" for i in range(8)]
    lines += [f"vldg v{i}, [s15+{8 * i}]" for i in range(1, 14)]
    lines += [f"sld s{i}, [s15+{128 + i}]" for i in range(1, 14)]

    body, pending = [], []
    for n in range(body_len):
        for lbl in [p for p in pending if p[1] == n]:
            body.append(f"{lbl[0]}:")
        pending = [p for p in pending if p[1] != n]
        k = rng.random()
        if k < 0.20:
            body.append(f"{rng.choice(SSS)} s{r()}, s{r(0)}, s{r(0)}")
        elif k < 0.25:
            body.append(f"saddi s{r()}, s{r(0)}, {rng.randint(-(1 << 17), (1 << 17) - 1)}")
        elif k < 0.27:
            body.append(f"slui s{r()}, {rng.randint(0, (1 << 18) - 1)}")
        elif k < 0.29:
            body.append(f"sget s{r()}, {rng.randint(0, 3)}")
        elif k < 0.52:
            body.append(f"{rng.choice(VVV)} v{r()}, v{r()}, v{r()}")
        elif k < 0.57:
            body.append(f"{rng.choice(['vadds', 'vmuls'])} v{r()}, v{r()}, s{r(0)}")
        elif k < 0.59:
            body.append(f"vbcast v{r()}, s{r(0)}")
        elif k < 0.60:
            body.append(f"vlane v{r()}")
        elif k < 0.63:
            body.append(f"vredsum s{r()}, v{r()}")
        elif k < 0.68:
            body.append(rng.choice([f"vcmplt v{r()}, v{r()}", f"vcmpeq v{r()}, v{r()}",
                                    "maskall", "masknot"]))
        elif k < 0.73:
            d = rng.choice(range(2, 13, 2))
            body.append(f"mma v{d}, v{r()}, v{r()}")
        elif k < 0.79:
            body.append(f"vsts v{r()}, [s15+{rng.randint(0, 56)}]")
        elif k < 0.85:
            body.append(f"vlds v{r()}, [s15+{rng.randint(0, 56)}]")
        elif k < 0.89:
            body.append(f"vldg v{r()}, [s15+{rng.randint(0, 140)}]")
        elif k < 0.91:
            body.append(f"sld s{r()}, [s15+{rng.randint(0, 140)}]")
        elif k < 0.94:
            body.append(f"vstg v{r()}, [s15+{1024 + rng.randint(0, 200)}]")
        elif k < 0.95:
            body.append(f"sst s{r(0)}, [s15+{1024 + rng.randint(0, 200)}]")
        elif k < 0.96:
            body.append("bar")
        else:
            lbl = f"L{n}"
            br = rng.choice(["beq", "bne", "blt"])
            body.append(f"{br} s{r(0)}, s{r(0)}, {lbl}")
            pending.append((lbl, n + rng.randint(1, 6)))
    body += [f"{p[0]}:" for p in pending]

    lines += body + ["maskall"]
    lines += [f"vstg v{i}, [s15+{2048 + 8 * i}]" for i in range(1, 14)]
    lines += [f"sst s{i}, [s15+{2048 + 128 + i}]" for i in range(1, 14)]
    lines += ["halt"]
    return "\n".join(lines)


# ---------------------------------------------------------------------------- runner

def run_one(vvp, name, asm, mem_init, nwaves, rng, lat=3, jitter=0, check=None):
    words = tvx.assemble(asm)
    if len(words) > IMEM_DEPTH:
        raise tvx.AsmError(f"program is {len(words)} words, imem holds {IMEM_DEPTH}")
    mem = list(mem_init) + [0] * (GMEM_WORDS - len(mem_init))
    d = os.path.join(BUILD, "tests", name)
    os.makedirs(d, exist_ok=True)
    prog_f, min_f, mout_f = (os.path.join(d, f) for f in ("prog.hex", "mem_in.hex", "mem_out.hex"))
    tvx.write_hex(prog_f, words, IMEM_DEPTH)
    tvx.write_hex(min_f, mem, GMEM_WORDS)
    with open(os.path.join(d, "prog.s"), "w") as f:
        f.write(asm)

    res = subprocess.run([find_tool("vvp"), "-n", vvp, f"+prog={prog_f}", f"+mem_in={min_f}",
                          f"+mem_out={mout_f}", f"+waves={nwaves}", f"+lat={lat}",
                          f"+jitter={jitter}", f"+seed={rng.randint(1, 1 << 30)}"],
                         capture_output=True, text=True)
    log = res.stdout + res.stderr
    m = re.search(r"TCU_RESULT cycles=(\d+) instret=(\d+)", log)
    if "TCU_TIMEOUT" in log or not m:
        return False, "timeout or no result", 0, 0
    cycles, instret = int(m.group(1)), int(m.group(2))

    rtl = tvx.read_hex(mout_f)
    model = tvx.TCUModel(words, mem, nwaves)
    ref = model.run()
    errs = []
    if None in rtl:
        errs.append(f"X/Z in RTL memory at word {rtl.index(None)}")
    diff = [i for i in range(GMEM_WORDS) if rtl[i] != ref[i]]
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
    return not errs, "; ".join(errs), cycles, instret


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--random", type=int, default=40, help="number of random programs")
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()

    vvp = build()
    rng = random.Random(args.seed)
    results = []

    print(f"{'test':<22}{'waves':>6}{'cycles':>8}{'instr':>8}{'IPC':>7}  result")
    for name, fn in DIRECTED:
        for lat, jit in ((3, 0), (20, 15)):
            asm, mem, nw, check = fn(random.Random(rng.random()))
            tag = f"{name}" + ("" if jit == 0 else "_slowmem")
            ok, msg, cyc, ins = run_one(vvp, tag, asm, mem, nw, rng, lat, jit, check)
            results.append(ok)
            ipc = f"{ins / cyc:.2f}" if cyc else "-"
            print(f"{tag:<22}{nw:>6}{cyc:>8}{ins:>8}{ipc:>7}  {'PASS' if ok else 'FAIL ' + msg}")

    rand_fail = 0
    for i in range(args.random):
        asm = random_program(rng)
        mem = [rng.getrandbits(32) for _ in range(1024)]
        nw = rng.choice([1, 2, 3, 4])
        ok, msg, cyc, ins = run_one(vvp, f"random_{i}", asm, mem, nw, rng,
                                    lat=rng.randint(1, 12), jitter=rng.randint(0, 10))
        results.append(ok)
        if not ok:
            rand_fail += 1
            print(f"{'random_' + str(i):<22}{nw:>6}{cyc:>8}{ins:>8}{'':>7}  FAIL {msg}")
    if args.random:
        print(f"{'random x' + str(args.random):<22}{'1-4':>6}{'':>8}{'':>8}{'':>7}  "
              f"{args.random - rand_fail}/{args.random} PASS")

    passed = sum(results)
    print(f"\n{passed}/{len(results)} tests passed")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
