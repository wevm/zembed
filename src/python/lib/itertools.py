"""Iterator building blocks, as CPython 3.15's `itertools` C module. Each tool is a class, as
in CPython, with its argument checks, errors and reprs."""

_MISSING = object()


class _op:
    @staticmethod
    def index(n):
        if type(n) is int:
            return n
        f = getattr(type(n), "__index__", None)
        if f is None:
            raise TypeError("'%s' object cannot be interpreted as an integer" % type(n).__name__)
        return f(n)


def _index(n, what):
    try:
        return _op.index(n)
    except TypeError:
        raise TypeError("%s must be an int, not %s" % (what, type(n).__name__)) from None


class count:
    def __init__(self, start=0, step=1):
        for v in (start, step):
            if not isinstance(v, (int, float, complex)) and not hasattr(type(v), "__add__"):
                raise TypeError("a number is required")
        self._n = start
        self._step = step

    def __iter__(self):
        return self

    def __next__(self):
        n = self._n
        self._n = n + self._step
        return n

    def __repr__(self):
        if self._step == 1 and type(self._step) is int:
            return "%s(%r)" % (type(self).__name__, self._n)
        return "%s(%r, %r)" % (type(self).__name__, self._n, self._step)


class cycle:
    def __init__(self, iterable, /):
        self._it = iter(iterable)
        self._saved = []
        self._i = 0
        self._first = True

    def __iter__(self):
        return self

    def __next__(self):
        if self._first:
            try:
                v = next(self._it)
                self._saved.append(v)
                return v
            except StopIteration:
                self._first = False
                self._it = None
        if not self._saved:
            raise StopIteration
        v = self._saved[self._i]
        self._i = (self._i + 1) % len(self._saved)
        return v


class repeat:
    def __init__(self, object, times=_MISSING):
        self._obj = object
        if times is _MISSING:
            self._left = None
        else:
            self._left = max(0, _index(times, "times"))

    def __iter__(self):
        return self

    def __next__(self):
        if self._left is None:
            return self._obj
        if self._left <= 0:
            raise StopIteration
        self._left -= 1
        return self._obj

    def __length_hint__(self):
        if self._left is None:
            raise TypeError("len() of unsized object")
        return self._left

    def __repr__(self):
        if self._left is None:
            return "%s(%r)" % (type(self).__name__, self._obj)
        return "%s(%r, %d)" % (type(self).__name__, self._obj, self._left)


class accumulate:
    def __init__(self, iterable, func=None, *, initial=None):
        self._it = iter(iterable)
        self._func = func
        self._total = _MISSING
        self._initial = initial

    def __iter__(self):
        return self

    def __next__(self):
        if self._initial is not None:
            self._total = self._initial
            self._initial = None
            return self._total
        v = next(self._it)
        if self._total is _MISSING:
            self._total = v
        elif self._func is None:
            self._total = self._total + v
        else:
            self._total = self._func(self._total, v)
        return self._total


class batched:
    def __init__(self, iterable, n, *, strict=False):
        n = _index(n, "n")
        if n < 1:
            raise ValueError("n must be at least one")
        self._it = iter(iterable)
        self._n = n
        self._strict = strict

    def __iter__(self):
        return self

    def __next__(self):
        if self._it is None:
            raise StopIteration
        out = []
        for _ in range(self._n):
            try:
                out.append(next(self._it))
            except StopIteration:
                self._it = None
                break
        if not out:
            raise StopIteration
        if self._strict and len(out) != self._n:
            raise ValueError("batched(): incomplete batch")
        return tuple(out)


class chain:
    def __init__(self, *iterables):
        self._source = iter(iterables)
        self._active = None

    @classmethod
    def from_iterable(cls, iterable, /):
        self = cls.__new__(cls)
        self._source = iter(iterable)
        self._active = None
        return self

    def __iter__(self):
        return self

    def __next__(self):
        while True:
            if self._active is None:
                if self._source is None:
                    raise StopIteration
                try:
                    self._active = iter(next(self._source))
                except StopIteration:
                    self._source = None
                    raise
            try:
                return next(self._active)
            except StopIteration:
                self._active = None

    def __class_getitem__(cls, item):
        import types
        return types.GenericAlias(cls, item)


class compress:
    def __init__(self, data, selectors):
        self._data = iter(data)
        self._sel = iter(selectors)

    def __iter__(self):
        return self

    def __next__(self):
        while True:
            d = next(self._data)
            if next(self._sel):
                return d


class dropwhile:
    def __init__(self, predicate, iterable, /):
        self._pred = predicate
        self._it = iter(iterable)
        self._dropping = True

    def __iter__(self):
        return self

    def __next__(self):
        while True:
            v = next(self._it)
            if self._dropping:
                if self._pred(v):
                    continue
                self._dropping = False
            return v


class filterfalse:
    def __init__(self, function, iterable, /):
        self._f = function
        self._it = iter(iterable)

    def __iter__(self):
        return self

    def __next__(self):
        while True:
            v = next(self._it)
            if not (bool(v) if self._f is None else self._f(v)):
                return v


class _grouper:
    def __init__(self, parent, key):
        self._parent = parent
        self._key = key

    def __iter__(self):
        return self

    def __next__(self):
        p = self._parent
        if p._grouper is not self:
            raise StopIteration
        if p._cur is _MISSING:
            p._step()
        if p._cur is _MISSING or p._curkey != self._key:
            raise StopIteration
        v = p._cur
        p._cur = _MISSING
        return v


class groupby:
    def __init__(self, iterable, key=None):
        self._it = iter(iterable)
        self._keyfunc = key
        self._cur = _MISSING
        self._curkey = _MISSING
        self._tgtkey = _MISSING
        self._grouper = None

    def _step(self):
        try:
            v = next(self._it)
        except StopIteration:
            self._cur = _MISSING
            self._done = True
            raise
        self._cur = v
        self._curkey = v if self._keyfunc is None else self._keyfunc(v)

    def __iter__(self):
        return self

    def __next__(self):
        self._grouper = None
        while True:
            if self._cur is _MISSING:
                self._step()
            if self._tgtkey is _MISSING or self._curkey != self._tgtkey:
                break
            self._cur = _MISSING
        self._tgtkey = self._curkey
        g = _grouper(self, self._tgtkey)
        self._grouper = g
        return (self._curkey, g)


class islice:
    def __init__(self, iterable, *args):
        if len(args) == 1:
            start, stop, step = None, args[0], None
        elif len(args) in (2, 3):
            start, stop = args[0], args[1]
            step = args[2] if len(args) == 3 else None
        else:
            raise TypeError("islice expected 2 to 4 arguments, got %d" % (len(args) + 1))

        def arg(v, name, default):
            if v is None:
                return default
            try:
                v = _op.index(v)
            except TypeError:
                raise ValueError("%s argument for islice() must be None or an integer: "
                                 "0 <= x <= sys.maxsize." % name) from None
            if v < 0:
                raise ValueError("%s argument for islice() must be None or an integer: "
                                 "0 <= x <= sys.maxsize." % name)
            return v
        self._start = arg(start, "Indices" if len(args) > 1 else "Stop", 0)
        self._stop = arg(stop, "Stop" if len(args) == 1 else "Indices", None)
        if len(args) > 1:
            self._start = arg(start, "Indices", 0)
            self._stop = arg(stop, "Stop", None)
        s = 1 if step is None else step
        try:
            s = _op.index(s)
        except TypeError:
            raise ValueError("Step for islice() must be a positive integer or None.") from None
        if s < 1:
            raise ValueError("Step for islice() must be a positive integer or None.")
        self._step = s
        self._it = iter(iterable)
        self._next = self._start
        self._pos = 0

    def __iter__(self):
        return self

    def __next__(self):
        if self._it is None:
            raise StopIteration
        if self._stop is not None and self._next >= self._stop:
            # Consume up to stop, as CPython does, then stop for good.
            while self._pos < self._stop:
                try:
                    next(self._it)
                except StopIteration:
                    break
                self._pos += 1
            self._it = None
            raise StopIteration
        while self._pos < self._next:
            try:
                next(self._it)
            except StopIteration:
                self._it = None
                raise
            self._pos += 1
        try:
            v = next(self._it)
        except StopIteration:
            self._it = None
            raise
        self._pos += 1
        self._next += self._step
        if self._stop is not None and self._next > self._stop:
            self._next = self._stop
        return v


class pairwise:
    def __init__(self, iterable, /):
        self._it = iter(iterable)
        self._old = _MISSING

    def __iter__(self):
        return self

    def __next__(self):
        if self._it is None:
            raise StopIteration
        if self._old is _MISSING:
            try:
                self._old = next(self._it)
            except StopIteration:
                self._it = None
                raise
        try:
            new = next(self._it)
        except StopIteration:
            self._it = None
            raise
        out = (self._old, new)
        self._old = new
        return out


class starmap:
    def __init__(self, function, iterable, /):
        self._f = function
        self._it = iter(iterable)

    def __iter__(self):
        return self

    def __next__(self):
        return self._f(*next(self._it))


class takewhile:
    def __init__(self, predicate, iterable, /):
        self._pred = predicate
        self._it = iter(iterable)
        self._done = False

    def __iter__(self):
        return self

    def __next__(self):
        if self._done:
            raise StopIteration
        v = next(self._it)
        if self._pred(v):
            return v
        self._done = True
        raise StopIteration


class _tee_link:
    __slots__ = ("value", "next")

    def __init__(self):
        self.value = _MISSING
        self.next = None


class _tee:
    def __init__(self, it, link):
        self._it = it
        self._link = link

    def __iter__(self):
        return self

    def __next__(self):
        link = self._link
        if link.next is None:
            link.value = next(self._it)
            link.next = _tee_link()
        self._link = link.next
        return link.value

    def __copy__(self):
        return _tee(self._it, self._link)


_tee.__name__ = _tee.__qualname__ = "_tee"


def tee(iterable, n=2, /):
    n = _index(n, "n")
    if n < 0:
        raise ValueError("n must be >= 0")
    if n == 0:
        return ()
    it = iter(iterable)
    if isinstance(it, _tee):
        first = it.__copy__()
    else:
        first = _tee(it, _tee_link())
    out = [first]
    for _ in range(n - 1):
        out.append(first.__copy__())
    return tuple(out)


class zip_longest:
    def __init__(self, *iterables, fillvalue=None):
        self._its = [iter(it) for it in iterables]
        self._fill = fillvalue
        self._active = len(self._its)

    def __iter__(self):
        return self

    def __next__(self):
        if not self._its or self._active == 0:
            raise StopIteration
        out = []
        for i, it in enumerate(self._its):
            if it is None:
                out.append(self._fill)
                continue
            try:
                out.append(next(it))
            except StopIteration:
                self._active -= 1
                if self._active == 0:
                    raise
                self._its[i] = None
                out.append(self._fill)
        return tuple(out)


class product:
    def __init__(self, *iterables, repeat=1):
        repeat = _index(repeat, "repeat")
        if repeat < 0:
            raise ValueError("repeat argument cannot be negative")
        pools = [tuple(p) for p in iterables] * repeat
        self._pools = pools
        self._idx = None
        self._done = any(not p for p in pools)

    def __iter__(self):
        return self

    def __next__(self):
        if self._done:
            raise StopIteration
        pools = self._pools
        if self._idx is None:
            self._idx = [0] * len(pools)
            return tuple(p[0] for p in pools)
        i = len(pools) - 1
        while i >= 0:
            self._idx[i] += 1
            if self._idx[i] < len(pools[i]):
                break
            self._idx[i] = 0
            i -= 1
        if i < 0:
            self._done = True
            raise StopIteration
        return tuple(p[j] for p, j in zip(pools, self._idx))


class combinations:
    def __init__(self, iterable, r):
        r = _index(r, "r")
        if r < 0:
            raise ValueError("r must be non-negative")
        self._pool = tuple(iterable)
        self._r = r
        self._idx = None
        self._done = r > len(self._pool)

    def __iter__(self):
        return self

    def __next__(self):
        if self._done:
            raise StopIteration
        pool, r = self._pool, self._r
        n = len(pool)
        if self._idx is None:
            self._idx = list(range(r))
            return tuple(pool[i] for i in self._idx)
        idx = self._idx
        for i in reversed(range(r)):
            if idx[i] != i + n - r:
                break
        else:
            self._done = True
            raise StopIteration
        idx[i] += 1
        for j in range(i + 1, r):
            idx[j] = idx[j - 1] + 1
        return tuple(pool[i] for i in idx)


class combinations_with_replacement:
    def __init__(self, iterable, r):
        r = _index(r, "r")
        if r < 0:
            raise ValueError("r must be non-negative")
        self._pool = tuple(iterable)
        self._r = r
        self._idx = None
        self._done = not self._pool and r > 0

    def __iter__(self):
        return self

    def __next__(self):
        if self._done:
            raise StopIteration
        pool, r = self._pool, self._r
        n = len(pool)
        if self._idx is None:
            self._idx = [0] * r
            return tuple(pool[i] for i in self._idx)
        idx = self._idx
        for i in reversed(range(r)):
            if idx[i] != n - 1:
                break
        else:
            self._done = True
            raise StopIteration
        idx[i:] = [idx[i] + 1] * (r - i)
        return tuple(pool[i] for i in idx)


class permutations:
    def __init__(self, iterable, r=None):
        pool = tuple(iterable)
        n = len(pool)
        r = n if r is None else _index(r, "r")
        if r < 0:
            raise ValueError("r must be non-negative")
        self._pool = pool
        self._r = r
        self._indices = list(range(n))
        self._cycles = list(range(n, n - r, -1))
        self._first = True
        self._done = r > n

    def __iter__(self):
        return self

    def __next__(self):
        if self._done:
            raise StopIteration
        pool, r = self._pool, self._r
        n = len(pool)
        indices, cycles = self._indices, self._cycles
        if self._first:
            self._first = False
            return tuple(pool[i] for i in indices[:r])
        for i in reversed(range(r)):
            cycles[i] -= 1
            if cycles[i] == 0:
                indices[i:] = indices[i + 1:] + indices[i:i + 1]
                cycles[i] = n - i
            else:
                j = cycles[i]
                indices[i], indices[-j] = indices[-j], indices[i]
                return tuple(pool[i] for i in indices[:r])
        self._done = True
        raise StopIteration


for _cls in (count, cycle, repeat, accumulate, batched, chain, compress, dropwhile, filterfalse,
             groupby, _grouper, islice, pairwise, starmap, takewhile, _tee, zip_longest, product,
             combinations, combinations_with_replacement, permutations):
    _cls.__module__ = "itertools"
del _cls
