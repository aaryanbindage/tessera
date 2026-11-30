"""Check tcu_mxu's floating-point modes (FP16, BF16, FP8 E4M3/E5M2, FP4 E2M1) against the exact reference in fp32.py.

Each vector is one 4x4x4 MMA (16 dot products). Operands are biased toward
the hard cases: products that cancel exactly, leaving tiny terms; subnormals;
results near overflow; and NaN / infinity combinations.

    python tools/test_mxu.py --n 5000
"""

import argparse
import os
import random
import subprocess
import sys

sys.path.insert(0, os.path.dirname(__file__))
import fp32  # noqa: E402
from run_tests import BUILD, ROOT, find_tool  # noqa: E402

KINDS = [fp32.FP16, fp32.BF16, fp32.E4M3, fp32.E5M2, fp32.E2M1]


def elem(rng, kind):
    eb, fb, _ = fp32.FORMATS[kind]
    bits = 1 + eb + fb
    if bits <= 8 or rng.random() < 0.2:
        return rng.getrandbits(bits)                     # small formats: every code matters
    top = (1 << eb) - 1
    s = rng.getrandbits(1) << (bits - 1)
    k = rng.random()
    if k < 0.55:
        mid = top // 2
        e = rng.randint(max(1, mid - 6), min(top - 1, mid + 6))
    elif k < 0.65:
        e = 0                                            # zero or subnormal
    elif k < 0.72:
        e = rng.randint(top - 3, top - 1)                # large
    elif k < 0.76:
        return s | (top << fb) | (rng.getrandbits(fb) if rng.random() < 0.5 else 0)  # inf / NaN
    else:
        e = rng.randint(1, top - 1)
    return s | (e << fb) | rng.getrandbits(fb)


def c_word(rng):
    k = rng.random()
    if k < 0.6:
        return (rng.getrandbits(1) << 31) | (rng.randint(110, 145) << 23) | rng.getrandbits(23)
    if k < 0.7:
        return rng.getrandbits(1) << 31 | rng.getrandbits(23)
    if k < 0.75:
        return rng.choice([0x7F800000, 0xFF800000, 0x7FC00000, 0x7F7FFFFF, 0xFF7FFFFF])
    return rng.getrandbits(32)


def mma_vector(rng):
    kind = rng.choice(KINDS)
    bits = fp32.elem_bits(kind)
    n, sign = 64 // bits, 1 << (bits - 1)
    A = [[elem(rng, kind) for _ in range(n)] for _ in range(4)]
    B = [[elem(rng, kind) for _ in range(n)] for _ in range(4)]      # B[col][k]
    C = [c_word(rng) for _ in range(16)]
    k = rng.random()
    if k < 0.15 and kind == fp32.BF16:
        # Tiny products: results land in the binary32 subnormal range or underflow.
        for M in (A, B):
            for row in M:
                for i in range(n):
                    row[i] = (rng.getrandbits(1) << 15) | (rng.randint(1, 70) << 7) | rng.getrandbits(7)
        C = [rng.choice([0, 0x80000000, rng.getrandbits(1) << 31 | rng.getrandbits(23)])
             for _ in range(16)]
    elif k < 0.3:
        # Total cancellation: products cancel in pairs and C is a signed zero.
        for r in range(4):
            for i in range(0, n, 2):
                A[r][i + 1] = A[r][i] ^ sign
        for col in range(4):
            for i in range(0, n, 2):
                B[col][i + 1] = B[col][i]
        C = [rng.choice([0, 0x80000000]) for _ in range(16)]
    elif k < 0.6:
        # Partial cancellation: the first two products cancel exactly.
        for r in range(4):
            A[r][1] = A[r][0] ^ sign
        for col in range(4):
            B[col][1] = B[col][0]
        if rng.random() < 0.5:
            C = [rng.getrandbits(1) << 31 | rng.getrandbits(23) for _ in range(16)]

    def pack(xs):
        v = sum(x << (bits * i) for i, x in enumerate(xs))
        return [v & 0xFFFFFFFF, v >> 32]
    a = sum((pack(A[r]) for r in range(4)), [])
    b = sum((pack(B[col]) for col in range(4)), [])
    exp = [fp32.dot_acc(A[r], B[col], C[4 * r + col], kind)
           for r in range(4) for col in range(4)]
    return a + b + C + [kind], exp


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=3000)
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()

    vvp = os.path.join(BUILD, "tb_mxu.vvp")
    res = subprocess.run([find_tool("iverilog"), "-g2012", "-o", vvp,
                          os.path.join(ROOT, "rtl", "tcu_mxu.sv"),
                          os.path.join(ROOT, "tb", "tb_mxu.sv")], capture_output=True, text=True)
    if res.returncode:
        sys.exit("iverilog failed:\n" + res.stderr)

    rng = random.Random(args.seed)
    vecs = [mma_vector(rng) for _ in range(args.n)]
    in_f, out_f = os.path.join(BUILD, "mxu_in.hex"), os.path.join(BUILD, "mxu_out.txt")
    with open(in_f, "w") as f:
        for words, _ in vecs:
            f.write("".join(f"{w:08x}\n" for w in words))
    subprocess.run([find_tool("vvp"), "-n", vvp, f"+in={in_f}", f"+out={out_f}", f"+n={args.n}"],
                   check=True, capture_output=True)

    fails, first = 0, None
    with open(out_f) as f:
        for (words, exp), line in zip(vecs, f):
            got = [int(t, 16) if "x" not in t else None for t in line.split()]
            for i, (g, e) in enumerate(zip(got, exp)):
                if g != e:
                    fails += 1
                    first = first or (f"kind={words[32]} element {i}: got "
                                      f"{g if g is None else f'{g:08x}'} want {e:08x}")
    print(f"{args.n} MMAs ({16 * args.n} dot products), {fails} mismatches"
          + (f"; first: {first}" if first else ""))
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
