"""Render the Mandelbrot set on the simulated Tessera compute unit.

Every lane computes one pixel in IEEE FP32 (vfmul / vfadd / vfsub). Each
iteration sets the lane mask to |z|^2 < 4, so pixels that escape stop updating
and their iteration count freezes. Waves take 8-pixel chunks round-robin.
The RTL result is checked word-for-word against the golden model.

    python tools/demo_mandelbrot.py [--config cu4|quad|prod] [--maxit 24]
"""

import argparse
import os
import random
import struct
import subprocess
import sys

sys.path.insert(0, os.path.dirname(__file__))
import run_tests as rt  # noqa: E402

W, H = 64, 32
XMIN, XMAX, YMIN, YMAX = -2.2, 1.0, -1.2, 1.2


def f32(x):
    return struct.unpack("<I", struct.pack("<f", x))[0]


def program(lanes, maxit):
    per_row = W // lanes
    lg_row = per_row.bit_length() - 1
    lg_l = lanes.bit_length() - 1
    return f"""
        sget s1, 0                  # chunk index (one chunk = {lanes} pixels)
        sget s3, 1                  # stride = number of waves
        li   s2, {W * H // lanes}
        li   s6, {f32(XMIN)}        # xmin
        li   s7, {f32((XMAX - XMIN) / W)}   # dx
        li   s8, {f32(YMIN)}        # ymin
        li   s9, {f32((YMAX - YMIN) / H)}   # dy
        li   s10, {f32(4.0)}
        li   s11, 1
        li   s13, {maxit}
    chunk:
        maskall
        li   s14, {per_row - 1}
        sand s4, s1, s14            # chunk within row
        li   s14, {lg_l}
        sshl s4, s4, s14            # x0 = chunk * lanes
        li   s14, {lg_row}
        sshr s5, s1, s14            # y
        vlane v1
        vadds v1, v1, s4
        vcvtif v1, v1               # x as float
        vbcast v10, s7
        vfmul v1, v1, v10
        vbcast v10, s6
        vfadd v1, v1, v10           # cx = xmin + x * dx
        vbcast v2, s5
        vcvtif v2, v2
        vbcast v10, s9
        vfmul v2, v2, v10
        vbcast v10, s8
        vfadd v2, v2, v10           # cy = ymin + y * dy
        vbcast v3, s0               # zx = 0
        vbcast v4, s0               # zy = 0
        vbcast v5, s0               # iteration count
        vbcast v9, s10              # 4.0
        li   s12, 0
    iter:
        vfmul v6, v3, v3            # zx^2
        vfmul v7, v4, v4            # zy^2
        vfadd v8, v6, v7
        vfcmplt v8, v9              # mask = lanes still inside |z| < 2
        vadds v5, v5, s11           # count++ on those lanes
        vfmul v10, v3, v4
        vfadd v10, v10, v10         # 2 zx zy
        vfadd v4, v10, v2           # zy = 2 zx zy + cy
        vfsub v10, v6, v7
        vfadd v3, v10, v1           # zx = zx^2 - zy^2 + cx
        saddi s12, s12, 1
        blt  s12, s13, iter
        maskall
        li   s14, {lanes}
        smul s15, s1, s14
        vstg v5, [s15+0]            # counts for this chunk
        sadd s1, s1, s3
        blt  s1, s2, chunk
        halt
    """


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", choices=list(rt.CONFIGS), default="cu4")
    ap.add_argument("--maxit", type=int, default=24)
    args = ap.parse_args()

    c = rt.Cfg(args.config, rt.CONFIGS[args.config])
    os.makedirs(rt.BUILD, exist_ok=True)
    vvp = os.path.join(rt.BUILD, f"demo_{c.name}.vvp")
    srcs = [os.path.join(rt.ROOT, "rtl", f) for f in rt.RTL] + [os.path.join(rt.ROOT, "tb", "tb_tcu.sv")]
    res = subprocess.run([rt.find_tool("iverilog"), "-g2012", "-I", os.path.join(rt.ROOT, "rtl"),
                          "-o", vvp] + [f"-Ptb_tcu.{k}={v}" for k, v in c.params.items()] + srcs,
                         capture_output=True, text=True)
    if res.returncode:
        sys.exit(res.stderr)

    ok, msg, cycles, instret, hits = rt.run_one(vvp, c, "demo_mandelbrot", program(c.L, args.maxit),
                                               [], c.W, random.Random(1), lat=10, jitter=4)
    counts = rt.tvx.read_hex(os.path.join(rt.BUILD, "tests", c.name, "demo_mandelbrot", "mem_out.hex"))
    shades = " .:-=+*#%@"
    for y in range(H):
        row = counts[y * W:(y + 1) * W]
        print("".join("@" if n >= args.maxit else shades[min(n * len(shades) // args.maxit, 8)]
                      for n in row))
    print(f"\n{c.nquad} quadrant(s) x {c.L} lanes, {c.W} waves | {cycles} cycles, {instret} instructions, "
          f"IPC {instret / cycles:.2f}, L1 hits {hits}")
    print("RTL matches golden model: " + ("yes" if ok else "NO: " + msg))


if __name__ == "__main__":
    main()
