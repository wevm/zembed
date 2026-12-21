"""Bisection algorithms, as CPython's `_bisect` module.

A search over an exact list or tuple whose compared items are all ints and floats or all
strs runs natively in `nat_rand.zig`. A search of a whole list with an int `lo` skips the
argument checks, which such a call always passes. Any other search, and every search with a `key`,
runs CPython's algorithm here, with the same comparisons in the same order.
"""
import _native

_missing = object()


def _signature_error(name, args, kw, a, x):
    for k in kw:
        raise TypeError("%s() got an unexpected keyword argument '%s'" % (name, k))
    if args:
        raise TypeError("%s() takes at most 4 positional arguments (%d given)"
                        % (name, 4 + len(args)))
    if a is _missing:
        raise TypeError("%s() missing required argument 'a' (pos 1)" % name)
    raise TypeError("%s() missing required argument 'x' (pos 2)" % name)


def _ssize(v, what):
    if not isinstance(v, int):
        index = getattr(type(v), "__index__", None)
        if index is None:
            if what == "hi":
                raise TypeError("argument should be integer or None, not '%s'"
                                % type(v).__name__)
            raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
        v = index(v)
    if v < -(1 << 63) or v >= 1 << 63:
        raise OverflowError("Python int too large to convert to C ssize_t")
    return v


def _bounds(lo, hi):
    """The `lo` and `hi` arguments, converted as the argument clinic converts them."""
    lo = _ssize(lo, "lo")
    if lo < 0:
        raise ValueError("lo cannot be negative")
    if hi is None:
        return lo, -1
    return lo, _ssize(hi, "hi")


def _sequence(a, hi):
    """The `hi` bound for `a`, after the checks CPython makes before searching."""
    if hi == -1:
        hi = len(a)
    if isinstance(a, dict):
        raise TypeError("%s is not a sequence" % type(a).__name__)
    if getattr(type(a), "__getitem__", None) is None:
        raise TypeError("'%s' object does not support indexing" % type(a).__name__)
    return hi


def _right(a, x, lo, hi, key):
    if key is None:
        while lo < hi:
            mid = (lo + hi) // 2
            if x < a[mid]:
                hi = mid
            else:
                lo = mid + 1
    else:
        while lo < hi:
            mid = (lo + hi) // 2
            if x < key(a[mid]):
                hi = mid
            else:
                lo = mid + 1
    return lo


def _left(a, x, lo, hi, key):
    if key is None:
        while lo < hi:
            mid = (lo + hi) // 2
            if a[mid] < x:
                lo = mid + 1
            else:
                hi = mid
    else:
        while lo < hi:
            mid = (lo + hi) // 2
            if key(a[mid]) < x:
                lo = mid + 1
            else:
                hi = mid
    return lo


def _search(a, x, lo, hi, key, right):
    hi = _sequence(a, hi)
    if key is None:
        r = _native.bisect_fast(a, x, lo, hi, right)
        if r is not NotImplemented:
            return r
    if right:
        return _right(a, x, lo, hi, key)
    return _left(a, x, lo, hi, key)


def _insert(a, index, x):
    if type(a) is list:
        list.insert(a, index, x)
    else:
        a.insert(index, x)


def bisect_right(a=_missing, x=_missing, lo=0, hi=None, *args, key=None, **kw):
    """Return the index where to insert item x in list a, assuming a is sorted."""
    if hi is None and key is None and type(a) is list and type(lo) is int and lo >= 0:
        r = _native.bisect_fast(a, x, lo, len(a), True)
        if r is not NotImplemented and x is not _missing and not args and not kw:
            return r
    if x is _missing or args or kw:
        _signature_error("bisect_right", args, kw, a, x)
    lo, hi = _bounds(lo, hi)
    return _search(a, x, lo, hi, key, True)


def bisect_left(a=_missing, x=_missing, lo=0, hi=None, *args, key=None, **kw):
    """Return the index where to insert item x in list a, assuming a is sorted."""
    if hi is None and key is None and type(a) is list and type(lo) is int and lo >= 0:
        r = _native.bisect_fast(a, x, lo, len(a), False)
        if r is not NotImplemented and x is not _missing and not args and not kw:
            return r
    if x is _missing or args or kw:
        _signature_error("bisect_left", args, kw, a, x)
    lo, hi = _bounds(lo, hi)
    return _search(a, x, lo, hi, key, False)


def insort_right(a=_missing, x=_missing, lo=0, hi=None, *args, key=None, **kw):
    """Insert item x in list a, and keep it sorted assuming a is sorted."""
    if x is _missing or args or kw:
        _signature_error("insort_right", args, kw, a, x)
    lo, hi = _bounds(lo, hi)
    index = _search(a, x if key is None else key(x), lo, hi, key, True)
    _insert(a, index, x)


def insort_left(a=_missing, x=_missing, lo=0, hi=None, *args, key=None, **kw):
    """Insert item x in list a, and keep it sorted assuming a is sorted."""
    if x is _missing or args or kw:
        _signature_error("insort_left", args, kw, a, x)
    lo, hi = _bounds(lo, hi)
    index = _search(a, x if key is None else key(x), lo, hi, key, False)
    _insert(a, index, x)


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
