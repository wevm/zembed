"""The containers behind `collections`, as CPython's `_collections`."""
import _native


class deque:
    # CPython's deque has no instance dict and accepts weak references.
    __slots__ = ("_maxlen", "_v", "__weakref__")

    def __reduce__(self):
        # The state is `object.__getstate__` over subclass slots, never deque's own two.
        state = getattr(self, "__dict__", None) or None
        slots = {}
        for cls in type(self).__mro__:
            if cls is deque:
                break
            names = cls.__dict__.get("__slots__", ())
            for name in (names,) if isinstance(names, str) else names:
                if name in ("__dict__", "__weakref__"):
                    continue
                if name.startswith("__") and not name.endswith("__"):
                    name = "_%s%s" % (cls.__name__.lstrip("_"), name)
                if hasattr(self, name):
                    slots[name] = getattr(self, name)
        if slots:
            state = (state, slots)
        args = () if self._maxlen is None else ((), self._maxlen)
        return (type(self), args, state, iter(self))

    def __init__(self, iterable=(), maxlen=None):
        if maxlen is not None:
            if not isinstance(maxlen, int):
                raise TypeError("an integer is required")
            if maxlen < 0:
                raise ValueError("maxlen must be non-negative")
        self._maxlen = maxlen
        self._v = []
        self.extend(iterable)

    @property
    def maxlen(self):
        return self._maxlen

    def _trim_left(self):
        if self._maxlen is not None and len(self._v) > self._maxlen:
            del self._v[:len(self._v) - self._maxlen]

    def _trim_right(self):
        if self._maxlen is not None and len(self._v) > self._maxlen:
            del self._v[self._maxlen:]

    def append(self, x):
        self._v.append(x)
        if self._maxlen is not None:
            self._trim_left()

    def appendleft(self, x):
        self._v.insert(0, x)
        if self._maxlen is not None:
            self._trim_right()

    def extend(self, iterable):
        if iterable is self:
            iterable = list(iterable)
        for x in iterable:
            self.append(x)

    def extendleft(self, iterable):
        if iterable is self:
            iterable = list(iterable)
        for x in iterable:
            self.appendleft(x)

    def pop(self):
        v = self._v
        if not v:
            raise IndexError("pop from an empty deque")
        return v.pop()

    def popleft(self):
        v = self._v
        if not v:
            raise IndexError("pop from an empty deque")
        return v.pop(0)

    def clear(self):
        self._v.clear()

    def copy(self):
        return deque(self._v, self._maxlen)

    __copy__ = copy

    def count(self, x):
        return self._v.count(x)

    def index(self, x, start=0, stop=None):
        try:
            return self._v.index(x, start, len(self._v) if stop is None else stop)
        except ValueError:
            raise ValueError("%r is not in deque" % (x,)) from None

    def insert(self, i, x):
        if self._maxlen is not None and len(self._v) >= self._maxlen:
            raise IndexError("deque already at its maximum size")
        self._v.insert(i, x)

    def remove(self, x):
        try:
            self._v.remove(x)
        except ValueError:
            raise ValueError("deque.remove(x): x not in deque") from None

    def reverse(self):
        self._v.reverse()

    def rotate(self, n=1):
        k = len(self._v)
        if k:
            n %= k
            if n:
                self._v[:] = self._v[-n:] + self._v[:-n]

    def __len__(self):
        return len(self._v)

    def __bool__(self):
        return bool(self._v)

    def __iter__(self):
        return iter(list(self._v))

    def __reversed__(self):
        return reversed(list(self._v))

    def __contains__(self, x):
        return x in self._v

    def __getitem__(self, i):
        if isinstance(i, slice):
            raise TypeError("sequence index must be integer, not 'slice'")
        try:
            return self._v[i]
        except IndexError:
            raise IndexError("deque index out of range") from None

    def __setitem__(self, i, x):
        if isinstance(i, slice):
            raise TypeError("sequence index must be integer, not 'slice'")
        try:
            self._v[i] = x
        except IndexError:
            raise IndexError("deque index out of range") from None

    def __delitem__(self, i):
        if isinstance(i, slice):
            raise TypeError("sequence index must be integer, not 'slice'")
        try:
            del self._v[i]
        except IndexError:
            raise IndexError("deque index out of range") from None

    def __add__(self, other):
        if not isinstance(other, deque):
            raise TypeError("can only concatenate deque (not \"%s\") to deque" % type(other).__name__)
        return deque(self._v + other._v, self._maxlen)

    def __iadd__(self, other):
        self.extend(other)
        return self

    def __mul__(self, n):
        return deque(self._v * n, self._maxlen)

    __rmul__ = __mul__

    def __imul__(self, n):
        self._v *= n
        self._trim_left()
        return self

    def __eq__(self, other):
        if isinstance(other, deque):
            return self._v == other._v
        return NotImplemented

    def __ne__(self, other):
        if isinstance(other, deque):
            return self._v != other._v
        return NotImplemented

    def __lt__(self, other):
        if isinstance(other, deque):
            return self._v < other._v
        return NotImplemented

    def __le__(self, other):
        if isinstance(other, deque):
            return self._v <= other._v
        return NotImplemented

    def __gt__(self, other):
        if isinstance(other, deque):
            return self._v > other._v
        return NotImplemented

    def __ge__(self, other):
        if isinstance(other, deque):
            return self._v >= other._v
        return NotImplemented

    __hash__ = None

    def __repr__(self):
        if self._maxlen is None:
            return "deque(%r)" % (self._v,)
        return "deque(%r, maxlen=%d)" % (self._v, self._maxlen)

    # A subscript returns a generic alias, as `deque[int]` does in CPython.
    __class_getitem__ = classmethod(type(list[int]))


class defaultdict(dict):
    def __init__(self, default_factory=None, *args, **kwargs):
        if default_factory is not None and not callable(default_factory):
            raise TypeError("first argument must be callable or None")
        dict.__init__(self, *args, **kwargs)
        self.default_factory = default_factory

    def __missing__(self, key):
        if self.default_factory is None:
            raise KeyError(key)
        v = self.default_factory()
        self[key] = v
        return v

    def copy(self):
        return defaultdict(self.default_factory, self)

    __copy__ = copy

    def __repr__(self):
        return "defaultdict(%r, %s)" % (self.default_factory, dict.__repr__(self))

    def __or__(self, other):
        if not isinstance(other, dict):
            return NotImplemented
        r = self.copy()
        r.update(other)
        return r


class _deque_iterator:
    def __init__(self, d, index=0):
        self._it = iter(list(d)[index:])

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._it)


# A read-only field of a named tuple: item `index`, documented by `doc`. The slot owns
# `__doc__`, so the class carries no docstring, as CPython requires.
class _tuplegetter:
    __slots__ = ("_index", "__doc__")

    def __init__(self, index, doc):
        self._index = index
        self.__doc__ = doc

    def __get__(self, obj, owner=None):
        if obj is None:
            return self
        return obj[self._index]

    def __set__(self, obj, value):
        raise AttributeError("can't set attribute")

    def __delete__(self, obj):
        raise AttributeError("can't delete attribute")

    def __reduce__(self):
        return (type(self), (self._index, self.__doc__))


_missing = object()


def _stored_key(mapping, elem, h):
    # The key of `mapping` equal to `elem`, compared as a dict lookup compares: identity,
    # then the stored key's `__eq__`.
    for k in _native.candidates(mapping, h):
        if k is elem or k == elem:
            return k
    return _missing


def _count_elements(mapping, iterable):
    # A dict that inherits `get` and `__setitem__` counts an exact list or tuple natively
    # until an item needs Python. That item counts here as CPython's C fast path counts
    # every item: one hash, a lookup, the addition, then the lookup that stores the count.
    i = _native.count_elements(mapping, iterable, 0)
    if i is None:
        get = mapping.get
        for elem in iterable:
            mapping[elem] = get(elem, 0) + 1
        return
    while i < len(iterable):
        elem = iterable[i]
        h = hash(elem)
        k = _stored_key(mapping, elem, h)
        n = 1 if k is _missing else _native.dict_get_hashed(mapping, k, h, 0) + 1
        k = _stored_key(mapping, elem, h)
        _native.dict_set_hashed(mapping, elem if k is _missing else k, n, h)
        i = _native.count_elements(mapping, iterable, i + 1)


deque.__module__ = defaultdict.__module__ = "collections"
