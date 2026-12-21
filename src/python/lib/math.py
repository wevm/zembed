"""Mathematical functions on floats and integers, as CPython's `math` module."""
import _native

pi = 3.141592653589793
e = 2.718281828459045
tau = 6.283185307179586
inf = float("inf")
nan = float("nan")


def _f(x):
    if type(x) is float:
        return x
    if isinstance(x, float):
        return float(x)
    if isinstance(x, int):
        return float(x)
    f = getattr(type(x), "__float__", None)
    if f is not None:
        r = f(x)
        if not isinstance(r, float):
            raise TypeError("%s.__float__ returned non-float (type %s)" % (type(x).__name__, type(r).__name__))
        return r
    i = getattr(type(x), "__index__", None)
    if i is not None:
        return float(i(x))
    raise TypeError("must be real number, not %s" % type(x).__name__)


_DOMAIN = {
    0: "expected a nonnegative input, got %r",
    2: "expected a positive input, got %r",
    3: "expected a positive input, got %r",
    4: "expected a positive input, got %r",
    5: "expected a finite input, got %r",
    6: "expected a finite input, got %r",
    7: "expected a finite input, got %r",
    8: "expected a number in range from -1 up to 1, got %r",
    9: "expected a number in range from -1 up to 1, got %r",
    15: "expected argument value not less than 1, got %r",
    16: "expected a number between -1 and 1, got %r",
    17: "expected a noninteger or positive integer, got %r",
    18: "expected a noninteger or positive integer, got %r",
    20: "expected argument value > -1, got %r",
}


def _one(op):
    msg = _DOMAIN.get(op)

    def f(x):
        # A float skips the conversion call, which the hot callers of `exp` and `sqrt` pass.
        if type(x) is not float:
            x = _f(x)
        try:
            return _native.math1(op, x)
        except ValueError:
            if msg is None:
                raise
            if x == 0.0 and msg.startswith("expected a positive"):
                raise ValueError("expected a positive input") from None
            raise ValueError(msg % (x,)) from None
    return f


sqrt = _one(0)
exp = _one(1)
log2 = _one(3)
log10 = _one(4)
sin = _one(5)
cos = _one(6)
tan = _one(7)
asin = _one(8)
acos = _one(9)
atan = _one(10)
sinh = _one(11)
cosh = _one(12)
tanh = _one(13)
asinh = _one(14)
acosh = _one(15)
atanh = _one(16)
gamma = _one(17)
lgamma = _one(18)
expm1 = _one(19)
log1p = _one(20)
cbrt = _one(21)
exp2 = _one(22)
erf = _one(23)
erfc = _one(24)
for _n in ("sqrt", "exp", "log2", "log10", "sin", "cos", "tan", "asin", "acos", "atan", "sinh",
           "cosh", "tanh", "asinh", "acosh", "atanh", "gamma", "lgamma", "expm1", "log1p", "cbrt",
           "exp2", "erf", "erfc"):
    globals()[_n].__name__ = _n
    globals()[_n].__qualname__ = _n


def _log_int(x):
    # The log of an int too large for a float: scale it down by a power of two.
    if x <= 0:
        raise ValueError("expected a positive input")
    n = x.bit_length() - 1000
    if n <= 0:
        return _native.math1(2, float(x))
    return _native.math1(2, float(x >> n)) + n * 0.6931471805599453


def log(x, base=None):
    if isinstance(x, int) and not isinstance(x, bool) and x > (1 << 1000):
        r = _log_int(x)
    else:
        r = _one(2)(x)
    if base is None:
        return r
    b = log(base)
    if b == 0:
        raise ZeroDivisionError("division by zero")
    return r / b


def atan2(y, x):
    return _native.math2(0, _f(y), _f(x))


def pow(x, y):
    return _native.math2(1, _f(x), _f(y))


def fmod(x, y):
    return _native.math2(2, _f(x), _f(y))


def copysign(x, y):
    return _native.math2(4, _f(x), _f(y))


def remainder(x, y):
    return _native.math2(5, _f(x), _f(y))


def nextafter(x, y, *, steps=None):
    if steps is None:
        return _native.math2(6, _f(x), _f(y))
    steps = _index(steps)
    if steps < 0:
        raise ValueError("steps must be a non-negative integer")
    x = _f(x)
    for _ in range(steps):
        x = _native.math2(6, x, _f(y))
    return x


def hypot(*coords):
    return _native.math_norm([_f(c) for c in coords])


def dist(p, q):
    p = tuple(p)
    q = tuple(q)
    if len(p) != len(q):
        raise ValueError("both points must have the same number of dimensions")
    return _native.math_norm([_f(a) - _f(b) for a, b in zip(p, q)])


def fabs(x):
    return abs(_f(x))


def isnan(x):
    x = _f(x)
    return x != x


def isinf(x):
    x = _f(x)
    return x == inf or x == -inf


def isfinite(x):
    x = _f(x)
    return not (x != x or x == inf or x == -inf)


def isclose(a, b, *, rel_tol=1e-09, abs_tol=0.0):
    a = _f(a)
    b = _f(b)
    rel_tol = _f(rel_tol)
    abs_tol = _f(abs_tol)
    if rel_tol < 0.0 or abs_tol < 0.0:
        raise ValueError("tolerances must be non-negative")
    if a == b:
        return True
    if isinf(a) or isinf(b):
        return False
    diff = abs(b - a)
    return diff <= abs(rel_tol * b) or diff <= abs(rel_tol * a) or diff <= abs_tol


def _index(n):
    if isinstance(n, int):
        return int(n)
    i = getattr(type(n), "__index__", None)
    if i is None:
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(n).__name__)
    return i(n)


def _rounder(name):
    def f(x):
        m = getattr(type(x), name, None)
        if m is not None and not isinstance(x, float):
            return m(x)
        x = _f(x)
        if x != x:
            raise ValueError("cannot convert float NaN to integer")
        if x == inf or x == -inf:
            raise OverflowError("cannot convert float infinity to integer")
        return getattr(x, name)()
    return f


floor = _rounder("__floor__")
ceil = _rounder("__ceil__")
floor.__name__ = "floor"
ceil.__name__ = "ceil"


def trunc(x):
    m = getattr(type(x), "__trunc__", None)
    if m is None:
        raise TypeError("type %s doesn't define __trunc__ method" % type(x).__name__)
    return m(x)


def modf(x):
    x = _f(x)
    if x != x:
        return (x, x)
    if x == inf or x == -inf:
        return (copysign(0.0, x), x)
    i = float(int(x))
    return (copysign(x - i, x), copysign(i, x))


def frexp(x):
    x = _f(x)
    if x == 0.0 or x != x or x == inf or x == -inf:
        return (x, 0)
    bits = _native.float_bits(x, 8) & 0xFFFFFFFFFFFFFFFF
    exp = (bits >> 52) & 0x7FF
    if exp == 0:
        m, e = frexp(x * 4503599627370496.0)
        return (m, e - 52)
    bits = (bits & ~(0x7FF << 52)) | (1022 << 52)
    return (_native.bits_float(bits, 8), exp - 1022)


def ldexp(x, i):
    x = _f(x)
    if not isinstance(i, int):
        raise TypeError("Expected an int as second argument to ldexp.")
    if x == 0.0 or x != x or x == inf or x == -inf:
        return x
    if i > 2100:
        raise OverflowError("math range error")
    if i < -2200:
        return copysign(0.0, x)
    # Scale in steps that stay in range, so subnormal results round once.
    while i > 1000:
        x *= 2.0 ** 1000
        i -= 1000
    while i < -1000:
        x *= 2.0 ** -1000
        i += 1000
    r = x * 2.0 ** i
    if r == inf or r == -inf:
        raise OverflowError("math range error")
    return r


def factorial(n):
    if isinstance(n, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    n = _index(n)
    if n < 0:
        raise ValueError("factorial() not defined for negative values")
    r = 1
    for i in range(2, n + 1):
        r *= i
    return r


def gcd(*integers):
    r = 0
    for n in integers:
        n = abs(_index(n))
        while n:
            r, n = n, r % n
    return r


def lcm(*integers):
    r = 1
    for n in integers:
        n = abs(_index(n))
        if n == 0:
            return 0
        r = r * n // gcd(r, n)
    return r


def isqrt(n):
    n = _index(n)
    if n < 0:
        raise ValueError("isqrt() argument must be nonnegative")
    if n == 0:
        return 0
    x = 1 << ((n.bit_length() + 1) // 2)
    while True:
        y = (x + n // x) // 2
        if y >= x:
            return x
        x = y


def comb(n, k):
    n = _index(n)
    k = _index(k)
    if n < 0:
        raise ValueError("n must be a non-negative integer")
    if k < 0:
        raise ValueError("k must be a non-negative integer")
    if k > n:
        return 0
    k = min(k, n - k)
    r = 1
    for i in range(k):
        r = r * (n - i) // (i + 1)
    return r


def perm(n, k=None):
    n = _index(n)
    if k is None:
        return factorial(n)
    k = _index(k)
    if n < 0:
        raise ValueError("n must be a non-negative integer")
    if k < 0:
        raise ValueError("k must be a non-negative integer")
    if k > n:
        return 0
    r = 1
    for i in range(n - k + 1, n + 1):
        r *= i
    return r


def prod(iterable, *, start=1):
    r = start
    for x in iterable:
        r = r * x
    return r


def fsum(iterable):
    # Shewchuk's algorithm with exact partials, as CPython's msum. A list or tuple of floats
    # and small ints runs natively.
    r = _native.fsum_fast(iterable)
    if r is not NotImplemented:
        return r
    partials = []
    special = 0.0
    inf_sum = 0.0
    for x in iterable:
        x = xsave = _f(x)
        i = 0
        for y in partials:
            if abs(x) < abs(y):
                x, y = y, x
            hi = x + y
            lo = y - (hi - x)
            if lo:
                partials[i] = lo
                i += 1
            x = hi
        del partials[i:]
        if x != x or x == inf or x == -inf:
            # A finite item that leaves a non-finite total overflowed on the way.
            if not (xsave != xsave or xsave == inf or xsave == -inf):
                raise OverflowError("intermediate overflow in fsum")
            if xsave == inf or xsave == -inf:
                inf_sum += xsave
            special += xsave
            partials.clear()
        elif x:
            partials.append(x)
    if special:
        if inf_sum != inf_sum:
            raise ValueError("-inf + inf in fsum")
        return special
    n = len(partials)
    hi = 0.0
    if n:
        n -= 1
        hi = partials[n]
        lo = 0.0
        while n > 0:
            x = hi
            n -= 1
            y = partials[n]
            hi = x + y
            yr = hi - x
            lo = y - yr
            if lo:
                break
        if n > 0 and ((lo < 0 and partials[n - 1] < 0) or (lo > 0 and partials[n - 1] > 0)):
            y = lo * 2
            x = hi + y
            yr = x - hi
            if y == yr:
                hi = x
    return hi


def degrees(x):
    return _f(x) * (180.0 / pi)


def radians(x):
    return _f(x) * (pi / 180.0)


def ulp(x):
    x = _f(x)
    if x != x:
        return x
    x = abs(x)
    if x == inf:
        return x
    y = nextafter(x, inf)
    if y == inf:
        return x - nextafter(x, -inf)
    return y - x


def sumprod(p, q):
    r = 0
    for a, b in zip(p, q, strict=True):
        r += a * b
    return r


def fma(x, y, z):
    return _native.math_fma(_f(x), _f(y), _f(z))


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
