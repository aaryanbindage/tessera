"""TVX (Tessera Vector ISA) assembler and golden reference model.

The model is the executable specification: every RTL test compares the
simulated global memory against what this model produces.
"""

import re

import fp32

MASK32 = 0xFFFFFFFF

# name: (opcode, operand format)
#   N     no operands                 halt
#   SSS   sd, sa, sb                  sadd s1, s2, s3
#   VVV   vd, va, vb                  vadd v1, v2, v3
#   VVS   vd, va, sb                  vadds v1, v2, s3
#   SSI   sd, sa, imm                 saddi s1, s2, -5
#   SI    sd, imm                     slui s1, 3 / sget s1, 0
#   VS    vd, sa                      vbcast v1, s2
#   SV    sd, va                      vredsum s1, v2
#   V     vd                          vlane v1
#   V2    vd, va                      vcvtif v1, v2
#   VV    va, vb                      vcmplt v1, v2
#   MS    sd, [sa+imm]                sld s1, [s2+4]
#   MV    vd, [sa+imm]                vldg v1, [s2+8]
#   BR    sa, sb, label               beq s1, s2, loop
#   J     label                       jmp loop
OPS = {
    "nop": (0x00, "N"), "halt": (0x01, "N"),
    "sadd": (0x02, "SSS"), "ssub": (0x03, "SSS"), "smul": (0x04, "SSS"),
    "sand": (0x05, "SSS"), "sor": (0x06, "SSS"), "sxor": (0x07, "SSS"),
    "sshl": (0x08, "SSS"), "sshr": (0x09, "SSS"),
    "saddi": (0x0A, "SSI"), "slui": (0x0B, "SI"),
    "beq": (0x0C, "BR"), "bne": (0x0D, "BR"), "blt": (0x0E, "BR"), "jmp": (0x0F, "J"),
    "sget": (0x10, "SI"), "sld": (0x11, "MS"), "sst": (0x12, "MS"),
    "vfadd": (0x14, "VVV"), "vfsub": (0x15, "VVV"), "vfmul": (0x16, "VVV"), "vfma": (0x17, "VVV"),
    "vfmin": (0x18, "VVV"), "vfmax": (0x19, "VVV"), "vfcmplt": (0x1A, "VV"), "vfcmpeq": (0x1B, "VV"),
    "vcvtif": (0x1C, "V2"), "vcvtfi": (0x1D, "V2"),
    "vadd": (0x20, "VVV"), "vsub": (0x21, "VVV"), "vmul": (0x22, "VVV"),
    "vand": (0x23, "VVV"), "vor": (0x24, "VVV"), "vxor": (0x25, "VVV"),
    "vshl": (0x26, "VVV"), "vshr": (0x27, "VVV"), "vmin": (0x28, "VVV"), "vmax": (0x29, "VVV"),
    "vadds": (0x2A, "VVS"), "vmuls": (0x2B, "VVS"), "vbcast": (0x2C, "VS"), "vlane": (0x2D, "V"),
    "vmac": (0x2E, "VVV"), "vdp4": (0x2F, "VVV"), "vredsum": (0x30, "SV"),
    "vcmplt": (0x31, "VV"), "vcmpeq": (0x32, "VV"), "maskall": (0x33, "N"), "masknot": (0x34, "N"),
    "vsra": (0x35, "VVV"),
    "vlds": (0x38, "MV"), "vsts": (0x39, "MV"), "vldg": (0x3A, "MV"), "vstg": (0x3B, "MV"),
    "mma": (0x3D, "VVV"), "mma.f16": (0x3D, "VVV"), "mma.bf16": (0x3D, "VVV"),
    "mma.e4m3": (0x3D, "VVV"), "mma.e5m2": (0x3D, "VVV"), "mma.e2m1": (0x3D, "VVV"),
    "bar": (0x3E, "N"),
}
MMA_KINDS = {"mma.f16": fp32.FP16, "mma.bf16": fp32.BF16, "mma.e4m3": fp32.E4M3,
             "mma.e5m2": fp32.E5M2, "mma.e2m1": fp32.E2M1}
OPNAME = {code: name for name, (code, _) in OPS.items() if "." not in name}

SGET_WAVE_ID, SGET_NWAVES, SGET_LANES, SGET_CU_ID, SGET_CYCLES, SGET_QUAD_ID = range(6)


class AsmError(Exception):
    pass


def _sext(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


def _to_s32(v):
    return _sext(v, 32)


def _reg(tok, kind, line):
    m = re.fullmatch(kind + r"(\d+)", tok.strip().lower())
    if not m or int(m.group(1)) > 15:
        raise AsmError(f"line {line}: expected {kind}0-{kind}15, got '{tok}'")
    return int(m.group(1))


def _imm(tok, line, symbols=None):
    tok = tok.strip()
    try:
        return int(tok, 0)
    except ValueError:
        if symbols is not None and tok in symbols:
            return symbols[tok]
        raise AsmError(f"line {line}: bad immediate '{tok}'")


def _mem(tok, line, symbols):
    m = re.fullmatch(r"\[\s*(s\d+)\s*(?:([+-])\s*([^\]]+?))?\s*\]", tok.strip().lower())
    if not m:
        raise AsmError(f"line {line}: expected [sN+imm], got '{tok}'")
    base = _reg(m.group(1), "s", line)
    off = _imm(m.group(3), line, symbols) if m.group(3) else 0
    return base, (-off if m.group(2) == "-" else off)


def _split_operands(rest):
    out, depth, cur = [], 0, ""
    for ch in rest:
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def _expand_pseudo(mn, ops, line):
    """Return a list of (mnemonic, operands) for pseudo-instructions."""
    if mn == "li":
        if len(ops) != 2:
            raise AsmError(f"line {line}: li takes sd, value")
        val = _imm(ops[1], line) & MASK32
        if -(1 << 17) <= _to_s32(val) < (1 << 17):
            return [("saddi", [ops[0], "s0", str(_to_s32(val))])]
        hi, lo = val >> 14, val & 0x3FFF
        seq = [("slui", [ops[0], str(hi)])]
        if lo:
            seq.append(("saddi", [ops[0], ops[0], str(lo)]))
        return seq
    if mn == "mov":
        return [("sadd", [ops[0], ops[1], "s0"])]
    if mn == "vmov":
        return [("vor", [ops[0], ops[1], ops[1]])]
    return [(mn, ops)]


def assemble(src, symbols=None):
    """Assemble TVX source into a list of 32-bit instruction words.

    `symbols` maps names to integer constants usable as immediates.
    """
    symbols = dict(symbols or {})
    items, labels = [], {}
    for lineno, raw in enumerate(src.splitlines(), 1):
        text = re.split(r"[#;]", raw, maxsplit=1)[0].strip()
        while True:
            m = re.match(r"([A-Za-z_]\w*)\s*:\s*(.*)", text)
            if not m:
                break
            labels[m.group(1)] = len(items)
            text = m.group(2).strip()
        if not text:
            continue
        parts = text.split(None, 1)
        mn = parts[0].lower()
        ops = _split_operands(parts[1]) if len(parts) > 1 else []
        for pmn, pops in _expand_pseudo(mn, ops, lineno):
            items.append((lineno, pmn, pops))

    words = []
    for pc, (line, mn, ops) in enumerate(items):
        if mn not in OPS:
            raise AsmError(f"line {line}: unknown instruction '{mn}'")
        code, fmt = OPS[mn]
        rd = ra = rb = 0
        imm = 0
        imm_bits = 18
        expect = {"N": 0, "SSS": 3, "VVV": 3, "VVS": 3, "SSI": 3, "SI": 2, "VS": 2,
                  "SV": 2, "V": 1, "V2": 2, "VV": 2, "MS": 2, "MV": 2, "BR": 3, "J": 1}[fmt]
        if len(ops) != expect:
            raise AsmError(f"line {line}: {mn} expects {expect} operands, got {len(ops)}")
        if fmt == "SSS":
            rd, ra, rb = (_reg(o, "s", line) for o in ops)
        elif fmt == "VVV":
            rd, ra, rb = (_reg(o, "v", line) for o in ops)
            if mn.startswith("mma") and rd % 2:
                raise AsmError(f"line {line}: mma destination must be an even v register")
        elif fmt == "VVS":
            rd, ra, rb = _reg(ops[0], "v", line), _reg(ops[1], "v", line), _reg(ops[2], "s", line)
        elif fmt == "SSI":
            rd, ra, imm = _reg(ops[0], "s", line), _reg(ops[1], "s", line), _imm(ops[2], line, symbols)
        elif fmt == "SI":
            rd, imm = _reg(ops[0], "s", line), _imm(ops[1], line, symbols)
        elif fmt == "VS":
            rd, ra = _reg(ops[0], "v", line), _reg(ops[1], "s", line)
        elif fmt == "SV":
            rd, ra = _reg(ops[0], "s", line), _reg(ops[1], "v", line)
        elif fmt == "V":
            rd = _reg(ops[0], "v", line)
        elif fmt == "V2":
            rd, ra = _reg(ops[0], "v", line), _reg(ops[1], "v", line)
        elif fmt == "VV":
            ra, rb = _reg(ops[0], "v", line), _reg(ops[1], "v", line)
        elif fmt in ("MS", "MV"):
            rd = _reg(ops[0], "s" if fmt == "MS" else "v", line)
            ra, imm = _mem(ops[1], line, symbols)
        elif fmt == "BR":
            ra, rb = _reg(ops[0], "s", line), _reg(ops[1], "s", line)
            if ops[2] not in labels:
                raise AsmError(f"line {line}: unknown label '{ops[2]}'")
            imm, imm_bits = labels[ops[2]] - pc, 14
        elif fmt == "J":
            if ops[0] not in labels:
                raise AsmError(f"line {line}: unknown label '{ops[0]}'")
            imm = labels[ops[0]] - pc

        if mn == "slui":
            if not 0 <= imm < (1 << 18):
                raise AsmError(f"line {line}: slui immediate out of range")
        elif not -(1 << (imm_bits - 1)) <= imm < (1 << (imm_bits - 1)):
            raise AsmError(f"line {line}: immediate {imm} does not fit in {imm_bits} bits")

        word = (code << 26) | (rd << 22) | (ra << 18)
        if fmt == "BR":
            word |= (rb << 14) | (imm & 0x3FFF)
        elif fmt in ("SSS", "VVV", "VVS", "VV"):
            word |= rb << 14
            word |= MMA_KINDS.get(mn, 0)
        else:
            word |= imm & 0x3FFFF
        words.append(word)
    return words


# ---------------------------------------------------------------------------- model

def _dot(x, w, n):
    """Signed int8 dot product of n bytes packed little-endian in ints x and w."""
    return sum(_sext(x >> (8 * k), 8) * _sext(w >> (8 * k), 8) for k in range(n))


class Wave:
    def __init__(self, wid, lanes):
        self.id = wid
        self.pc = 0
        self.s = [0] * 16
        self.v = [[0] * lanes for _ in range(16)]
        self.mask = [True] * lanes
        self.active = True
        self.at_bar = False


class TCUModel:
    """Instruction-level model of one Tessera Compute Unit (all quadrants).

    Waves are interleaved round-robin, one instruction at a time. Programs that
    are free of cross-wave races (synchronised with `bar`) produce the same
    memory image as the RTL regardless of interleaving.
    """

    def __init__(self, prog, gmem, nwaves, lanes=8, imem_depth=256,
                 scratch_words=1024, cu_id=0, nquad=1):
        assert lanes % 8 == 0, "MMA works on 8-lane groups"
        self.nquad = nquad
        self.prog = list(prog) + [0] * (imem_depth - len(prog))
        self.gmem = list(gmem)
        self.lanes = lanes
        self.imem_depth = imem_depth
        self.scratch = [0] * scratch_words
        self.nwaves = nwaves
        self.cu_id = cu_id
        self.waves = [Wave(w, lanes) for w in range(nwaves)]
        self.instret = 0

    def _g(self, addr):
        return addr % len(self.gmem)

    def run(self, max_steps=2_000_000):
        rr = 0
        steps = 0
        while any(w.active for w in self.waves):
            live = [w for w in self.waves if w.active]
            if all(w.at_bar for w in live):
                for w in live:
                    w.at_bar = False
            for k in range(self.nwaves):
                w = self.waves[(rr + k) % self.nwaves]
                if w.active and not w.at_bar:
                    self.step(w)
                    rr = (w.id + 1) % self.nwaves
                    break
            steps += 1
            if steps > max_steps:
                raise RuntimeError("model did not finish (infinite loop?)")
        return self.gmem

    def step(self, w):
        ins = self.prog[w.pc]
        op = ins >> 26
        rd, ra, rb = (ins >> 22) & 15, (ins >> 18) & 15, (ins >> 14) & 15
        imm18, imm14 = _sext(ins, 18), _sext(ins, 14)
        name = OPNAME.get(op, "nop")
        L = self.lanes
        s, v = w.s, w.v
        sa, sb = s[ra], s[rb]
        nxt = (w.pc + 1) % self.imem_depth
        self.instret += 1

        def sw(val):
            if rd:
                s[rd] = val & MASK32

        def vw(vals):
            for i in range(L):
                if w.mask[i]:
                    v[rd][i] = vals[i] & MASK32

        A, B, C = v[ra], v[rb], v[rd]
        if name == "halt":
            w.active = False
            return
        elif name == "sadd": sw(sa + sb)
        elif name == "ssub": sw(sa - sb)
        elif name == "smul": sw(sa * sb)
        elif name == "sand": sw(sa & sb)
        elif name == "sor": sw(sa | sb)
        elif name == "sxor": sw(sa ^ sb)
        elif name == "sshl": sw(sa << (sb & 31))
        elif name == "sshr": sw(sa >> (sb & 31))
        elif name == "saddi": sw(sa + imm18)
        elif name == "slui": sw((ins & 0x3FFFF) << 14)
        elif name == "sget":
            sel = ins & 7
            sw({SGET_WAVE_ID: w.id, SGET_NWAVES: self.nwaves, SGET_LANES: L,
                SGET_CU_ID: self.cu_id, SGET_QUAD_ID: w.id % self.nquad}.get(sel, 0))
        elif name in ("beq", "bne", "blt"):
            taken = {"beq": sa == sb, "bne": sa != sb, "blt": _to_s32(sa) < _to_s32(sb)}[name]
            if taken:
                nxt = (w.pc + imm14) % self.imem_depth
        elif name == "jmp":
            nxt = (w.pc + imm18) % self.imem_depth
        elif name == "sld":
            sw(self.gmem[self._g(sa + imm18)])
        elif name == "sst":
            self.gmem[self._g(sa + imm18)] = s[rd]
        elif name == "vadd": vw([A[i] + B[i] for i in range(L)])
        elif name == "vsub": vw([A[i] - B[i] for i in range(L)])
        elif name == "vmul": vw([A[i] * B[i] for i in range(L)])
        elif name == "vand": vw([A[i] & B[i] for i in range(L)])
        elif name == "vor": vw([A[i] | B[i] for i in range(L)])
        elif name == "vxor": vw([A[i] ^ B[i] for i in range(L)])
        elif name == "vshl": vw([A[i] << (B[i] & 31) for i in range(L)])
        elif name == "vshr": vw([A[i] >> (B[i] & 31) for i in range(L)])
        elif name == "vsra": vw([_to_s32(A[i]) >> (B[i] & 31) for i in range(L)])
        elif name == "vmin": vw([A[i] if _to_s32(A[i]) < _to_s32(B[i]) else B[i] for i in range(L)])
        elif name == "vmax": vw([A[i] if _to_s32(A[i]) > _to_s32(B[i]) else B[i] for i in range(L)])
        elif name == "vadds": vw([A[i] + sb for i in range(L)])
        elif name == "vmuls": vw([A[i] * sb for i in range(L)])
        elif name == "vbcast": vw([sa] * L)
        elif name == "vlane": vw(list(range(L)))
        elif name == "vmac": vw([C[i] + A[i] * B[i] for i in range(L)])
        elif name == "vdp4": vw([C[i] + _dot(A[i], B[i], 4) for i in range(L)])
        elif name == "vredsum": sw(sum(A[i] for i in range(L) if w.mask[i]))
        elif name == "vcmplt": w.mask = [_to_s32(A[i]) < _to_s32(B[i]) for i in range(L)]
        elif name == "vcmpeq": w.mask = [A[i] == B[i] for i in range(L)]
        elif name == "maskall": w.mask = [True] * L
        elif name == "masknot": w.mask = [not m for m in w.mask]
        elif name in ("vlds", "vsts", "vldg", "vstg"):
            base = (sa + imm18) & MASK32
            if name == "vlds":
                vw([self.scratch[(base + i) % len(self.scratch)] for i in range(L)])
            elif name == "vldg":
                vw([self.gmem[self._g(base + i)] for i in range(L)])
            else:
                mem = self.scratch if name == "vsts" else self.gmem
                for i in range(L):
                    if w.mask[i]:
                        mem[(base + i) % len(mem)] = C[i]
        elif name == "mma":
            # one independent 4x8 x 8x4 product per 8-lane group
            lo, hi = rd & ~1, rd | 1
            new_lo, new_hi = list(v[lo]), list(v[hi])
            kind = ins & 7
            for g in range(0, L, 8):
                acc = v[lo][g:g + 8] + v[hi][g:g + 8]
                out = []
                if kind in fp32.FORMATS:
                    eb = fp32.elem_bits(kind)
                    n, m = 64 // eb, (1 << eb) - 1
                    for r in range(4):
                        arow = A[g + 2 * r] | (A[g + 2 * r + 1] << 32)
                        xs = [(arow >> (eb * k)) & m for k in range(n)]
                        for c in range(4):
                            bcol = B[g + 2 * c] | (B[g + 2 * c + 1] << 32)
                            ws = [(bcol >> (eb * k)) & m for k in range(n)]
                            out.append(fp32.dot_acc(xs, ws, acc[4 * r + c], kind))
                    new_lo[g:g + 8], new_hi[g:g + 8] = out[:8], out[8:]
                    continue
                for r in range(4):
                    arow = A[g + 2 * r] | (A[g + 2 * r + 1] << 32)
                    for c in range(4):
                        bcol = B[g + 2 * c] | (B[g + 2 * c + 1] << 32)
                        out.append((acc[4 * r + c] + _dot(arow, bcol, 8)) & MASK32)
                new_lo[g:g + 8], new_hi[g:g + 8] = out[:8], out[8:]
            v[lo], v[hi] = new_lo, new_hi
        elif name in ("vfadd", "vfsub", "vfmul", "vfmin", "vfmax"):
            f = {"vfadd": fp32.fadd, "vfsub": fp32.fsub, "vfmul": fp32.fmul,
                 "vfmin": fp32.fmin, "vfmax": fp32.fmax}[name]
            vw([f(A[i], B[i]) for i in range(L)])
        elif name == "vfma": vw([fp32.fma(A[i], B[i], C[i]) for i in range(L)])
        elif name == "vfcmplt": w.mask = [fp32.fcmplt(A[i], B[i]) for i in range(L)]
        elif name == "vfcmpeq": w.mask = [fp32.fcmpeq(A[i], B[i]) for i in range(L)]
        elif name == "vcvtif": vw([fp32.cvt_if(A[i]) for i in range(L)])
        elif name == "vcvtfi": vw([fp32.cvt_fi(A[i]) for i in range(L)])
        elif name == "bar":
            w.at_bar = True
        # nop and unassigned opcodes do nothing
        w.pc = nxt


def write_hex(path, words, depth):
    with open(path, "w") as f:
        for i in range(depth):
            f.write(f"{(words[i] if i < len(words) else 0) & MASK32:08x}\n")


def read_hex(path):
    out = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("//"):
                out.append(int(line, 16) if "x" not in line.lower() else None)
    return out
