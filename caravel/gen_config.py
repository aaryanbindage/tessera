"""Write the OpenLane 2 configuration for hardening tessera_tc as a macro.

Reads the SRAM macro's size from its LEF, stacks the eight global-memory
banks in a column along the left edge of the die with a routing halo, and
leaves the rest of the die for standard cells.

    python caravel/gen_config.py --sram-dir <sky130_sram_2kbyte_1rw1r_32x512_8 dir> \
        [--die 2800x3400] [--period 25] > caravel/openlane/tessera_tc/config.json

The caravel_user_project user area is 2920 x 3520 um; the default die leaves
a margin for the wrapper's power rings.
"""

import argparse
import json
import os
import re
import sys

SRAM = "sky130_sram_2kbyte_1rw1r_32x512_8"
BANKS = 8
HALO = 40.0           # um of routing space around each macro


def lef_size(path):
    with open(path) as f:
        m = re.search(r"SIZE\s+([\d.]+)\s+BY\s+([\d.]+)", f.read())
    if not m:
        sys.exit(f"no SIZE statement in {path}")
    return float(m.group(1)), float(m.group(2))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sram-dir", required=True,
                    help="directory with the macro's lef/, gds/, lib/ (sky130_sram_macros repo)")
    ap.add_argument("--die", default="2800x3400", help="die size in um, WxH")
    ap.add_argument("--period", type=float, default=25.0, help="clock period in ns")
    args = ap.parse_args()

    d = args.sram_dir
    lef = os.path.join(d, f"{SRAM}.lef")
    w, h = lef_size(lef)
    die_w, die_h = (float(x) for x in args.die.split("x"))

    # One column if it fits, otherwise two.
    per_col = BANKS if BANKS * (h + HALO) + HALO <= die_h else (BANKS + 1) // 2
    cols = (BANKS + per_col - 1) // per_col
    if cols * (w + HALO) + HALO > die_w / 2:
        sys.exit(f"{BANKS} macros of {w}x{h} um leave too little room on a {args.die} die")

    instances = {}
    for b in range(BANKS):
        col, row = divmod(b, per_col)
        x = HALO + col * (w + HALO)
        y = HALO + row * (h + HALO)
        # instance path after flattening: u_gmem.g_bank[b].u_bank.g_macro.u_macro
        name = f"u_gmem.g_bank\\[{b}\\].u_bank.g_macro.u_macro"
        instances[name] = {"location": [round(x, 2), round(y, 2)], "orientation": "N"}

    cfg = {
        "DESIGN_NAME": "tessera_tc",
        "VERILOG_FILES": ["dir::../../../build/caravel/tessera_tc.v"],
        "CLOCK_PORT": "clk",
        "CLOCK_PERIOD": args.period,
        "FP_SIZING": "absolute",
        "DIE_AREA": [0, 0, die_w, die_h],
        "PL_TARGET_DENSITY_PCT": 45,
        "VDD_NETS": ["vccd1"],
        "GND_NETS": ["vssd1"],
        "MACROS": {
            SRAM: {
                "gds": [f"{os.path.join(d, SRAM)}.gds"],
                "lef": [lef],
                "lib": {"*": [os.path.join(d, f"{SRAM}_TT_1p8V_25C.lib")]},
                "nl": [os.path.join(d, f"{SRAM}.v")],
                "instances": instances,
            }
        },
        "PDN_MACRO_CONNECTIONS": [f"{n.replace(chr(92), '')} vccd1 vssd1 vccd1 vssd1" for n in instances],
        "RT_MAX_LAYER": "met4",
        "FP_PDN_MULTILAYER": False,
        "MAGIC_DEF_LABELS": False,
        "QUIT_ON_SYNTH_CHECKS": False,
    }
    json.dump(cfg, sys.stdout, indent=2)
    print()


if __name__ == "__main__":
    main()
