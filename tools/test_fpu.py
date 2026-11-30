"""Check tcu_fma and tcu_fpu against the exact reference in fp32.py.

Vectors mix uniformly random bit patterns with values chosen to hit the hard
cases: subnormals, zeros of both signs, infinities, NaNs, values near overflow
and underflow, and c = -(a*b) so the FMA cancels massively.

    python tools/test_fpu.py --n 200000
"""

import argparse
import os
import random
import subprocess
import sys

sys.path.insert(0, os.path.dirname(__file__))
import fp32  # noqa: E402
from run_tests import BUILD, ROOT, find_tool  # noqa: E402,F401

SPECIAL = [0x00000000, 0x80000000, 0x7F800000, 0xFF800000, 0x7FC00000, 0x7F800001,
           0x00000001, 0x80000001, 0x007FFFFF, 0x00800000, 0x7F7FFFFF, 0xFF7FFFFF,
           0x3F800000, 0xBF800000, 0x3F800001, 0x3F7FFFFF, 0x4B000000, 0x4F000000,
           0xCF000000, 0x34000000, 0x0C000000]


def operand(rng):
    k = rng.random()
    if k < 0.40:
        return rng.getrandbits(32)
    if k < 0.55:
        return rng.choice(SPECIAL)
    if k < 0.70:  # subnormal or tiny normal
        return (rng.getrandbits(1) << 31) | (rng.randint(0, 3) << 23) | rng.getrandbits(23)
    if k < 0.80:  # near the top of the range
        return (rng.getrandbits(1) << 31) | (rng.randint(250, 254) << 23) | rng.getrandbits(23)
    if k < 0.90:  # small integers, good for conversions
        return rng.randint(-1000, 1000) & 0xFFFFFFFF
    # moderate magnitudes so products and addends are comparable
    return (rng.getrandbits(1) << 31) | (rng.randint(110, 145) << 23) | rng.getrandbits(23)


def vectors(rng, n):
    out = []
    for _ in range(n):
        a, b = operand(rng), operand(rng)
        k = rng.random()
        if k < 0.12:  # product exactly halfway between floats, tiny c breaks the tie
            a = (rng.getrandbits(1) << 31) | (rng.randint(60, 190) << 23) | rng.getrandbits(22) << 1 | 1
            b = rng.choice([0x3FC00000, 0xBFC00000, 0x40400000, 0x3F400000])
            pe = (fp32.fmul(a, b) >> 23) & 0xFF
            c = (rng.getrandbits(1) << 31) | (max(1, pe - rng.randint(30, 70)) << 23) | rng.getrandbits(23)
        elif k < 0.25:  # massive cancellation: c is the rounded product, negated, maybe nudged
            c = fp32.fmul(a, b) ^ 0x80000000
            if not fp32.is_nan(c) and rng.random() < 0.5:
                c = (c + rng.choice([-1, 1])) & 0xFFFFFFFF
        elif k < 0.32:  # c close in exponent to the product
            p = fp32.fmul(a, b)
            c = (p & 0xFF800000) ^ (rng.getrandbits(1) << 31) | rng.getrandbits(23)
        else:
            c = operand(rng)
        out.append((a, b, c))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=100000)
    ap.add_argument("--seed", type=int, default=1)
    args = ap.parse_args()

    os.makedirs(BUILD, exist_ok=True)
    vvp = os.path.join(BUILD, "tb_fpu.vvp")
    res = subprocess.run([find_tool("iverilog"), "-g2012", "-o", vvp,
                          os.path.join(ROOT, "rtl", "tcu_fpu.sv"), os.path.join(ROOT, "rtl", "tcu_fma.sv"),
                          os.path.join(ROOT, "tb", "tb_fpu.sv")], capture_output=True, text=True)
    if res.returncode:
        sys.exit("iverilog failed:\n" + res.stderr)

    rng = random.Random(args.seed)
    vecs = vectors(rng, args.n)
    in_f, out_f = os.path.join(BUILD, "fpu_in.hex"), os.path.join(BUILD, "fpu_out.txt")
    with open(in_f, "w") as f:
        for v in vecs:
            f.write("".join(f"{x:08x}\n" for x in v))
    subprocess.run([find_tool("vvp"), "-n", vvp, f"+in={in_f}", f"+out={out_f}", f"+n={args.n}"],
                   check=True, capture_output=True)

    names = ["fma", "min", "max", "lt", "eq", "cvt_if", "cvt_fi"]
    fails = {n: 0 for n in names}
    first = {}
    with open(out_f) as f:
        for (a, b, c), line in zip(vecs, f):
            got = line.split()
            exp = [fp32.fma(a, b, c), fp32.fmin(a, b), fp32.fmax(a, b),
                   int(fp32.fcmplt(a, b)), int(fp32.fcmpeq(a, b)), fp32.cvt_if(a), fp32.cvt_fi(a)]
            for name, g, e in zip(names, got, exp):
                gv = int(g, 2) if name in ("lt", "eq") else int(g, 16) if "x" not in g else None
                if gv != e:
                    fails[name] += 1
                    first.setdefault(name, f"a={a:08x} b={b:08x} c={c:08x} got={g} want={e:08x}")
    total = sum(fails.values())
    for name in names:
        status = "PASS" if not fails[name] else f"FAIL {fails[name]}  e.g. {first[name]}"
        print(f"  {name:<7} {status}")
    print(f"{args.n} vectors, {total} mismatches")
    sys.exit(1 if total else 0)


if __name__ == "__main__":
    main()
