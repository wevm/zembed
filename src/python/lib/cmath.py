"""Mathematical functions for complex numbers, as CPython 3.14's `cmath` module.

Ported from `Modules/cmathmodule.c` (PSF license): the same formulas, the same guards against
spurious overflow and the same C99 Annex G special-value tables. A function that C sets
`EDOM` for raises ValueError, and one that sets `ERANGE` raises OverflowError.
"""
import math

pi = math.pi
e = math.e
tau = math.tau
inf = math.inf
nan = math.nan
infj = complex(0.0, inf)
nanj = complex(0.0, nan)

_DBL_MAX = 1.7976931348623157e308
_DBL_MIN = 2.2250738585072014e-308
_LARGE = _DBL_MAX / 4.0
_SQRT_LARGE = math.sqrt(_LARGE)
_LOG_LARGE = math.log(_LARGE)
_SQRT_DBL_MIN = math.sqrt(_DBL_MIN)
_SCALE_UP = 53
_SCALE_DOWN = -27
_LN2 = 0.6931471805599453094
_LN10 = 2.302585092994045684

_P = pi
_P14 = 0.25 * pi
_P12 = 0.5 * pi
_P34 = 0.75 * pi
_N = nan
_U = -9.5426319407711027e33


def _table(rows):
    # Each row lists the seven (real, imag) pairs for one class of the real part.
    return tuple(tuple(complex(r[i], r[i + 1]) for i in range(0, 14, 2)) for r in rows)


_I = inf
_ACOS = _table((
    (_P34, _I, _P, _I, _P, _I, _P, -_I, _P, -_I, _P34, -_I, _N, _I),
    (_P12, _I, _U, _U, _U, _U, _U, _U, _U, _U, _P12, -_I, _N, _N),
    (_P12, _I, _U, _U, _P12, 0., _P12, -0., _U, _U, _P12, -_I, _P12, _N),
    (_P12, _I, _U, _U, _P12, 0., _P12, -0., _U, _U, _P12, -_I, _P12, _N),
    (_P12, _I, _U, _U, _U, _U, _U, _U, _U, _U, _P12, -_I, _N, _N),
    (_P14, _I, 0., _I, 0., _I, 0., -_I, 0., -_I, _P14, -_I, _N, _I),
    (_N, _I, _N, _N, _N, _N, _N, _N, _N, _N, _N, -_I, _N, _N)))
_ACOSH = _table((
    (_I, -_P34, _I, -_P, _I, -_P, _I, _P, _I, _P, _I, _P34, _I, _N),
    (_I, -_P12, _U, _U, _U, _U, _U, _U, _U, _U, _I, _P12, _N, _N),
    (_I, -_P12, _U, _U, 0., -_P12, 0., _P12, _U, _U, _I, _P12, _N, _P12),
    (_I, -_P12, _U, _U, 0., -_P12, 0., _P12, _U, _U, _I, _P12, _N, _P12),
    (_I, -_P12, _U, _U, _U, _U, _U, _U, _U, _U, _I, _P12, _N, _N),
    (_I, -_P14, _I, -0., _I, -0., _I, 0., _I, 0., _I, _P14, _I, _N),
    (_I, _N, _N, _N, _N, _N, _N, _N, _N, _N, _I, _N, _N, _N)))
_ASINH = _table((
    (-_I, -_P14, -_I, -0., -_I, -0., -_I, 0., -_I, 0., -_I, _P14, -_I, _N),
    (-_I, -_P12, _U, _U, _U, _U, _U, _U, _U, _U, -_I, _P12, _N, _N),
    (-_I, -_P12, _U, _U, -0., -0., -0., 0., _U, _U, -_I, _P12, _N, _N),
    (_I, -_P12, _U, _U, 0., -0., 0., 0., _U, _U, _I, _P12, _N, _N),
    (_I, -_P12, _U, _U, _U, _U, _U, _U, _U, _U, _I, _P12, _N, _N),
    (_I, -_P14, _I, -0., _I, -0., _I, 0., _I, 0., _I, _P14, _I, _N),
    (_I, _N, _N, _N, _N, -0., _N, 0., _N, _N, _I, _N, _N, _N)))
_ATANH = _table((
    (-0., -_P12, -0., -_P12, -0., -_P12, -0., _P12, -0., _P12, -0., _P12, -0., _N),
    (-0., -_P12, _U, _U, _U, _U, _U, _U, _U, _U, -0., _P12, _N, _N),
    (-0., -_P12, _U, _U, -0., -0., -0., 0., _U, _U, -0., _P12, -0., _N),
    (0., -_P12, _U, _U, 0., -0., 0., 0., _U, _U, 0., _P12, 0., _N),
    (0., -_P12, _U, _U, _U, _U, _U, _U, _U, _U, 0., _P12, _N, _N),
    (0., -_P12, 0., -_P12, 0., -_P12, 0., _P12, 0., _P12, 0., _P12, 0., _N),
    (0., -_P12, _N, _N, _N, _N, _N, _N, _N, _N, 0., _P12, _N, _N)))
_COSH = _table((
    (_I, _N, _U, _U, _I, 0., _I, -0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (_N, 0., _U, _U, 1., 0., 1., -0., _U, _U, _N, 0., _N, 0.),
    (_N, 0., _U, _U, 1., -0., 1., 0., _U, _U, _N, 0., _N, 0.),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (_I, _N, _U, _U, _I, -0., _I, 0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _N, _N, _N, 0., _N, 0., _N, _N, _N, _N, _N, _N)))
_EXP = _table((
    (0., 0., _U, _U, 0., -0., 0., 0., _U, _U, 0., 0., 0., 0.),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (_N, _N, _U, _U, 1., -0., 1., 0., _U, _U, _N, _N, _N, _N),
    (_N, _N, _U, _U, 1., -0., 1., 0., _U, _U, _N, _N, _N, _N),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (_I, _N, _U, _U, _I, -0., _I, 0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _N, _N, _N, -0., _N, 0., _N, _N, _N, _N, _N, _N)))
_LOG = _table((
    (_I, -_P34, _I, -_P, _I, -_P, _I, _P, _I, _P, _I, _P34, _I, _N),
    (_I, -_P12, _U, _U, _U, _U, _U, _U, _U, _U, _I, _P12, _N, _N),
    (_I, -_P12, _U, _U, -_I, -_P, -_I, _P, _U, _U, _I, _P12, _N, _N),
    (_I, -_P12, _U, _U, -_I, -0., -_I, 0., _U, _U, _I, _P12, _N, _N),
    (_I, -_P12, _U, _U, _U, _U, _U, _U, _U, _U, _I, _P12, _N, _N),
    (_I, -_P14, _I, -0., _I, -0., _I, 0., _I, 0., _I, _P14, _I, _N),
    (_I, _N, _N, _N, _N, _N, _N, _N, _N, _N, _I, _N, _N, _N)))
_SINH = _table((
    (_I, _N, _U, _U, -_I, -0., -_I, 0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (0., _N, _U, _U, -0., -0., -0., 0., _U, _U, 0., _N, 0., _N),
    (0., _N, _U, _U, 0., -0., 0., 0., _U, _U, 0., _N, 0., _N),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (_I, _N, _U, _U, _I, -0., _I, 0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _N, _N, _N, -0., _N, 0., _N, _N, _N, _N, _N, _N)))
_SQRT = _table((
    (_I, -_I, 0., -_I, 0., -_I, 0., _I, 0., _I, _I, _I, _N, _I),
    (_I, -_I, _U, _U, _U, _U, _U, _U, _U, _U, _I, _I, _N, _N),
    (_I, -_I, _U, _U, 0., -0., 0., 0., _U, _U, _I, _I, _N, _N),
    (_I, -_I, _U, _U, 0., -0., 0., 0., _U, _U, _I, _I, _N, _N),
    (_I, -_I, _U, _U, _U, _U, _U, _U, _U, _U, _I, _I, _N, _N),
    (_I, -_I, _I, -0., _I, -0., _I, 0., _I, 0., _I, _I, _I, _N),
    (_I, -_I, _N, _N, _N, _N, _N, _N, _N, _N, _I, _I, _N, _N)))
_TANH = _table((
    (-1., 0., _U, _U, -1., -0., -1., 0., _U, _U, -1., 0., -1., 0.),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (-0., _N, _U, _U, -0., -0., -0., 0., _U, _U, -0., _N, -0., _N),
    (0., _N, _U, _U, 0., -0., 0., 0., _U, _U, 0., _N, 0., _N),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (1., 0., _U, _U, 1., -0., 1., 0., _U, _U, 1., 0., 1., 0.),
    (_N, _N, _N, _N, _N, -0., _N, 0., _N, _N, _N, _N, _N, _N)))
_RECT = _table((
    (_I, _N, _U, _U, -_I, 0., -_I, -0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (0., 0., _U, _U, -0., 0., -0., -0., _U, _U, 0., 0., 0., 0.),
    (0., 0., _U, _U, 0., -0., 0., 0., _U, _U, 0., 0., 0., 0.),
    (_N, _N, _U, _U, _U, _U, _U, _U, _U, _U, _N, _N, _N, _N),
    (_I, _N, _U, _U, _I, -0., _I, 0., _U, _U, _I, _N, _I, _N),
    (_N, _N, _N, _N, _N, 0., _N, 0., _N, _N, _N, _N, _N, _N)))
del _I

_copysign = math.copysign
_isfinite = math.isfinite
_isinf = math.isinf
_isnan = math.isnan


def _domain():
    return ValueError("math domain error")


def _range():
    return OverflowError("math range error")


def _kind(d):
    # CPython's `special_type`: 0 is -inf, 1 negative, 2 -0.0, 3 +0.0, 4 positive, 5 +inf
    # and 6 NaN.
    if _isfinite(d):
        if d != 0:
            return 4 if _copysign(1.0, d) == 1.0 else 1
        return 3 if _copysign(1.0, d) == 1.0 else 2
    if _isnan(d):
        return 6
    return 5 if d > 0 else 0


def _special(table, x, y):
    r = table[_kind(x)][_kind(y)]
    return r.real, r.imag


def _parts(z):
    # PyComplex_AsCComplex: a complex, then `__complex__`, then a real number.
    if type(z) is complex:
        return z.real, z.imag
    f = getattr(type(z), "__complex__", None)
    if f is not None:
        r = f(z)
        if not isinstance(r, complex):
            raise TypeError("__complex__ returned non-complex (type %s)" % type(r).__name__)
        return r.real, r.imag
    if isinstance(z, complex):
        return z.real, z.imag
    return math._f(z), 0.0


def _log1p(x):
    return x if x == 0.0 else math.log1p(x)


def _sqrt(x, y):
    if not _isfinite(x) or not _isfinite(y):
        return _special(_SQRT, x, y)
    if x == 0.0 and y == 0.0:
        return 0.0, y
    ax = abs(x)
    ay = abs(y)
    if ax < _DBL_MIN and ay < _DBL_MIN:
        ax = math.ldexp(ax, _SCALE_UP)
        s = math.ldexp(math.sqrt(ax + math.hypot(ax, math.ldexp(ay, _SCALE_UP))), _SCALE_DOWN)
    else:
        ax /= 8.0
        s = 2.0 * math.sqrt(ax + math.hypot(ax, ay / 8.0))
    d = ay / (2.0 * s)
    if x >= 0.0:
        return s, _copysign(d, y)
    return d, _copysign(s, y)


def _acos(x, y):
    if not _isfinite(x) or not _isfinite(y):
        return _special(_ACOS, x, y)
    if abs(x) > _LARGE or abs(y) > _LARGE:
        return (math.atan2(abs(y), x),
                -_copysign(math.log(math.hypot(x / 2.0, y / 2.0)) + _LN2 * 2.0, y))
    s1r, s1i = _sqrt(1.0 - x, -y)
    s2r, s2i = _sqrt(1.0 + x, y)
    return 2.0 * math.atan2(s1r, s2r), math.asinh(s2r * s1i - s2i * s1r)


def _acosh(x, y):
    if not _isfinite(x) or not _isfinite(y):
        return _special(_ACOSH, x, y)
    if abs(x) > _LARGE or abs(y) > _LARGE:
        return math.log(math.hypot(x / 2.0, y / 2.0)) + _LN2 * 2.0, math.atan2(y, x)
    s1r, s1i = _sqrt(x - 1.0, y)
    s2r, s2i = _sqrt(x + 1.0, y)
    return math.asinh(s1r * s2r + s1i * s2i), 2.0 * math.atan2(s1i, s2r)


def _asinh(x, y):
    if not _isfinite(x) or not _isfinite(y):
        return _special(_ASINH, x, y)
    if abs(x) > _LARGE or abs(y) > _LARGE:
        h = math.log(math.hypot(x / 2.0, y / 2.0)) + _LN2 * 2.0
        re = _copysign(h, x) if y >= 0.0 else -_copysign(h, -x)
        return re, math.atan2(y, abs(x))
    s1r, s1i = _sqrt(1.0 + y, -x)
    s2r, s2i = _sqrt(1.0 - y, x)
    return math.asinh(s1r * s2i - s2r * s1i), math.atan2(y, s1r * s2r - s1i * s2i)


def _atanh(x, y):
    if not _isfinite(x) or not _isfinite(y):
        return _special(_ATANH, x, y)
    if x < 0.0:
        # atanh(z) = -atanh(-z).
        r, i = _atanh(-x, -y)
        return -r, -i
    ay = abs(y)
    if x > _SQRT_LARGE or ay > _SQRT_LARGE:
        h = math.hypot(x / 2.0, y / 2.0)
        return x / 4.0 / h / h, _copysign(pi / 2.0, y)
    if x == 1.0 and ay < _SQRT_DBL_MIN:
        if ay == 0.0:
            raise _domain()
        return (-math.log(math.sqrt(ay) / math.sqrt(math.hypot(ay, 2.0))),
                _copysign(math.atan2(2.0, -ay) / 2, y))
    return (_log1p(4.0 * x / ((1 - x) * (1 - x) + ay * ay)) / 4.0,
            -math.atan2(-2.0 * y, (1 - x) * (1 + x) - ay * ay) / 2.0)


def _infinite_real(table, x, y, sign_re, sign_im, zero):
    # The special values of cosh, sinh and exp: an infinite real part with a finite nonzero
    # imaginary part takes its signs from cos(y) and sin(y).
    if _isinf(x) and _isfinite(y) and y != 0.0:
        scale = 0.0 if zero and x < 0 else inf
        return (sign_re * _copysign(scale, math.cos(y)),
                sign_im * _copysign(scale, math.sin(y)))
    return _special(table, x, y)


def _cosh(x, y):
    if not _isfinite(x) or not _isfinite(y):
        r = _infinite_real(_COSH, x, y, 1.0, 1.0 if x > 0 else -1.0, False)
        if _isinf(y) and not _isnan(x):
            raise _domain()
        return r
    if abs(x) > _LOG_LARGE:
        x1 = x - _copysign(1.0, x)
        r = math.cos(y) * math.cosh(x1) * e, math.sin(y) * math.sinh(x1) * e
    else:
        r = math.cos(y) * math.cosh(x), math.sin(y) * math.sinh(x)
    if _isinf(r[0]) or _isinf(r[1]):
        raise _range()
    return r


def _sinh(x, y):
    if not _isfinite(x) or not _isfinite(y):
        r = _infinite_real(_SINH, x, y, 1.0 if x > 0 else -1.0, 1.0, False)
        if _isinf(y) and not _isnan(x):
            raise _domain()
        return r
    if abs(x) > _LOG_LARGE:
        x1 = x - _copysign(1.0, x)
        r = math.cos(y) * math.sinh(x1) * e, math.sin(y) * math.cosh(x1) * e
    else:
        r = math.cos(y) * math.sinh(x), math.sin(y) * math.cosh(x)
    if _isinf(r[0]) or _isinf(r[1]):
        raise _range()
    return r


def _exp(x, y):
    if not _isfinite(x) or not _isfinite(y):
        r = _infinite_real(_EXP, x, y, 1.0, 1.0, True)
        if _isinf(y) and (_isfinite(x) or (_isinf(x) and x > 0)):
            raise _domain()
        return r
    if x > _LOG_LARGE:
        m = math.exp(x - 1.0)
        r = m * math.cos(y) * e, m * math.sin(y) * e
    else:
        m = math.exp(x)
        r = m * math.cos(y), m * math.sin(y)
    if _isinf(r[0]) or _isinf(r[1]):
        raise _range()
    return r


def _tanh(x, y):
    if not _isfinite(x) or not _isfinite(y):
        if _isinf(x) and _isfinite(y) and y != 0.0:
            r = (1.0 if x > 0 else -1.0), _copysign(0.0, 2.0 * math.sin(y) * math.cos(y))
        else:
            r = _special(_TANH, x, y)
        if _isinf(y) and _isfinite(x):
            raise _domain()
        return r
    if abs(x) > _LOG_LARGE:
        return _copysign(1.0, x), 4.0 * math.sin(y) * math.cos(y) * math.exp(-2.0 * abs(x))
    tx = math.tanh(x)
    ty = math.tan(y)
    cx = 1.0 / math.cosh(x)
    txty = tx * ty
    denom = 1.0 + txty * txty
    return tx * (1.0 + ty * ty) / denom, ((ty / denom) * cx) * cx


def _log(x, y):
    if not _isfinite(x) or not _isfinite(y):
        return _special(_LOG, x, y)
    ax = abs(x)
    ay = abs(y)
    if ax > _LARGE or ay > _LARGE:
        re = math.log(math.hypot(ax / 2.0, ay / 2.0)) + _LN2
    elif ax < _DBL_MIN and ay < _DBL_MIN:
        if ax > 0.0 or ay > 0.0:
            re = math.log(math.hypot(math.ldexp(ax, 53), math.ldexp(ay, 53))) - 53 * _LN2
        else:
            raise _domain()
    else:
        h = math.hypot(ax, ay)
        if 0.71 <= h <= 1.73:
            am = ax if ax > ay else ay
            an = ay if ax > ay else ax
            re = _log1p((am - 1) * (am + 1) + an * an) / 2.0
        else:
            re = math.log(h)
    return re, math.atan2(y, x)


def _rotate(f):
    # asin, atan, sin and tan: f(z) = -i g(iz).
    def g(x, y):
        r, i = f(-y, x)
        return i, -r
    return g


def _unary(name, f, doc):
    def wrapper(z, /):
        x, y = _parts(z)
        r, i = f(x, y)
        return complex(r, i)
    wrapper.__name__ = wrapper.__qualname__ = name
    wrapper.__doc__ = doc
    return wrapper


acos = _unary("acos", _acos, "Return the arc cosine of z.")
acosh = _unary("acosh", _acosh, "Return the inverse hyperbolic cosine of z.")
asin = _unary("asin", _rotate(_asinh), "Return the arc sine of z.")
asinh = _unary("asinh", _asinh, "Return the inverse hyperbolic sine of z.")
atan = _unary("atan", _rotate(_atanh), "Return the arc tangent of z.")
atanh = _unary("atanh", _atanh, "Return the inverse hyperbolic tangent of z.")
cos = _unary("cos", lambda x, y: _cosh(-y, x), "Return the cosine of z.")
cosh = _unary("cosh", _cosh, "Return the hyperbolic cosine of z.")
exp = _unary("exp", _exp, "Return the exponential value e**z.")
sin = _unary("sin", _rotate(_sinh), "Return the sine of z.")
sinh = _unary("sinh", _sinh, "Return the hyperbolic sine of z.")
sqrt = _unary("sqrt", _sqrt, "Return the square root of z.")
tan = _unary("tan", _rotate(_tanh), "Return the tangent of z.")
tanh = _unary("tanh", _tanh, "Return the hyperbolic tangent of z.")


def log10(z, /):
    """Return the base-10 logarithm of z."""
    r, i = _log(*_parts(z))
    return complex(r / _LN10, i / _LN10)


def log(z, base=None, /):
    """log(z[, base]) -> the logarithm of z to the given base."""
    x = complex(*_log(*_parts(z)))
    if base is None:
        return x
    y = complex(*_log(*_parts(base)))
    try:
        return x / y
    except ZeroDivisionError:
        raise _domain() from None


def phase(z, /):
    """Return argument, also known as the phase angle, of a complex."""
    x, y = _parts(z)
    phi = math.atan2(y, x)
    # CPython reads errno after the platform's atan2, which reports an underflow to zero as ERANGE.
    if y != 0.0 and phi == 0.0 and _isfinite(x) and _isfinite(y):
        raise _range()
    return phi


def polar(z, /):
    """Convert a complex from rectangular coordinates to polar coordinates."""
    x, y = _parts(z)
    phi = math.atan2(y, x)
    r = math.hypot(x, y)
    if _isinf(r) and _isfinite(x) and _isfinite(y):
        raise _range()
    return r, phi


def rect(r, phi, /):
    """Convert from polar coordinates to rectangular coordinates."""
    r = math._f(r)
    phi = math._f(phi)
    if not _isfinite(r) or not _isfinite(phi):
        if _isinf(r) and _isfinite(phi) and phi != 0.0:
            sign = 1.0 if r > 0 else -1.0
            z = sign * _copysign(inf, math.cos(phi)), sign * _copysign(inf, math.sin(phi))
        else:
            z = _special(_RECT, r, phi)
        if r != 0.0 and not _isnan(r) and _isinf(phi):
            raise _domain()
        return complex(*z)
    if phi == 0.0:
        return complex(r, r * phi)
    return complex(r * math.cos(phi), r * math.sin(phi))


def isfinite(z, /):
    """Return True if both the real and imaginary parts of z are finite, else False."""
    x, y = _parts(z)
    return _isfinite(x) and _isfinite(y)


def isnan(z, /):
    """Checks if the real or imaginary part of z not a number (NaN)."""
    x, y = _parts(z)
    return _isnan(x) or _isnan(y)


def isinf(z, /):
    """Checks if the real or imaginary part of z is infinite."""
    x, y = _parts(z)
    return _isinf(x) or _isinf(y)


def isclose(a, b, *, rel_tol=1e-09, abs_tol=0.0):
    """Determine whether two complex numbers are close in value."""
    ar, ai = _parts(a)
    br, bi = _parts(b)
    rel_tol = math._f(rel_tol)
    abs_tol = math._f(abs_tol)
    if rel_tol < 0.0 or abs_tol < 0.0:
        raise ValueError("tolerances must be non-negative")
    if ar == br and ai == bi:
        return True
    if _isinf(ar) or _isinf(ai) or _isinf(br) or _isinf(bi):
        return False
    diff = math.hypot(ar - br, ai - bi)
    return (diff <= rel_tol * math.hypot(br, bi) or diff <= rel_tol * math.hypot(ar, ai)
            or diff <= abs_tol)
