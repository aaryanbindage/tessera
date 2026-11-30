"""Exact IEEE-754 binary32 reference arithmetic for TVX floating-point ops.

Values are decoded to exact fractions, combined exactly and rounded once with
round-to-nearest-even, so this is independent of how the RTL computes them.
TVX uses default-NaN mode: every NaN result is 0x7FC00000.
"""

from fractions import Fraction

QNAN = 0x7FC00000
ONE = 0x3F800000
NEG_ZERO = 0x80000000
INT_MIN, INT_MAX = 0x80000000, 0x7FFFFFFF


def fields(x):
    return x >> 31, (x >> 23) & 0xFF, x & 0x7FFFFF


def is_nan(x):
    _, e, f = fields(x)
    return e == 255 and f != 0


def is_inf(x):
    _, e, f = fields(x)
    return e == 255 and f == 0


def is_zero(x):
    return x & 0x7FFFFFFF == 0


def to_frac(x):
    s, e, f = fields(x)
    mag = Fraction(f, 1 << 23) * Fraction(2) ** -126 if e == 0 else \
        Fraction((1 << 23) | f, 1 << 23) * Fraction(2) ** (e - 127)
    return -mag if s else mag


def round_frac(v, sign_if_zero=0):
    """Round an exact value to binary32, RNE, with overflow to infinity."""
    if v == 0:
        return sign_if_zero << 31
    sign = 1 if v < 0 else 0
    m = -v if sign else v
    e = m.numerator.bit_length() - m.denominator.bit_length()
    if Fraction(2) ** e > m:
        e -= 1
    ulp = max(e - 23, -149)
    q = m / Fraction(2) ** ulp
    n = q.numerator // q.denominator
    rem = q - n
    if rem > Fraction(1, 2) or (rem == Fraction(1, 2) and n & 1):
        n += 1
    if n == 1 << 24:
        n >>= 1
        ulp += 1
    expf = ulp + 150 if n >= 1 << 23 else 0
    if expf >= 255:
        return (sign << 31) | 0x7F800000
    return (sign << 31) | (expf << 23) | (n & 0x7FFFFF)


def fma(a, b, c):
    """round(a * b + c), one rounding."""
    if is_nan(a) or is_nan(b) or is_nan(c):
        return QNAN
    sp = (a >> 31) ^ (b >> 31)
    if (is_inf(a) or is_inf(b)) and (is_zero(a) or is_zero(b)):
        return QNAN
    if is_inf(a) or is_inf(b):
        if is_inf(c) and (c >> 31) != sp:
            return QNAN
        return (sp << 31) | 0x7F800000
    if is_inf(c):
        return c
    if is_zero(a) or is_zero(b):
        return ((sp & (c >> 31)) << 31) if is_zero(c) else c
    exact = to_frac(a) * to_frac(b) + to_frac(c)
    return round_frac(exact, 0)


def fadd(a, b):
    return fma(a, ONE, b)


def fsub(a, b):
    return fma(a, ONE, b ^ 0x80000000)


def fmul(a, b):
    return fma(a, b, NEG_ZERO)


def _less(a, b):
    """Numeric a < b for non-NaN values, treating -0 as less than +0."""
    if (a >> 31) != (b >> 31):
        return bool(a >> 31)
    if a >> 31:
        return (a & 0x7FFFFFFF) > (b & 0x7FFFFFFF)
    return a < b


def fmin(a, b):
    if is_nan(a) or is_nan(b):
        return QNAN
    return a if _less(a, b) or a == b else b


def fmax(a, b):
    if is_nan(a) or is_nan(b):
        return QNAN
    return b if _less(a, b) or a == b else a


def fcmplt(a, b):
    if is_nan(a) or is_nan(b) or (is_zero(a) and is_zero(b)):
        return False
    return _less(a, b)


def fcmpeq(a, b):
    if is_nan(a) or is_nan(b):
        return False
    return a == b or (is_zero(a) and is_zero(b))


def cvt_if(x):
    """Signed int32 to binary32, RNE."""
    v = x - (1 << 32) if x >> 31 else x
    return round_frac(Fraction(v), 0)


def cvt_fi(x):
    """binary32 to signed int32, truncating toward zero, saturating; NaN gives 0."""
    if is_nan(x):
        return 0
    if is_inf(x):
        return INT_MIN if x >> 31 else INT_MAX
    v = to_frac(x)
    t = int(v)  # truncates toward zero
    if t > 0x7FFFFFFF:
        return INT_MAX
    if t < -(1 << 31):
        return INT_MIN
    return t & 0xFFFFFFFF
