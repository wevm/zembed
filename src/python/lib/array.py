"""Arrays of numbers and characters of one C type, as CPython 3.15's `array` module.

An array keeps its items in a bytearray in x86_64 Linux's byte order and sizes, and
`nat_array.zig` encodes, decodes, compares, searches and moves them. This module checks
arguments, converts values that define `__index__`, `__float__` or `__complex__`, and tracks
buffer exports, as `Modules/arraymodule.c` does.

The machine has no reference counts, so an export ends when its memoryview is released or
collected. A resize that finds a live export runs a collection before it raises BufferError.
"""
import _native

typecodes = ("b", "B", "u", "w", "h", "H", "i", "I", "l", "L", "q", "Q", "e", "f", "d",
             "Zf", "Zd")

_SIZES = {"b": 1, "B": 1, "u": 4, "w": 4, "h": 2, "H": 2, "i": 4, "I": 4, "l": 8, "L": 8,
          "q": 8, "Q": 8, "e": 2, "f": 4, "d": 8, "Zf": 8, "Zd": 16}
_CODES = {c: c for c in typecodes}
_INTS = frozenset("bBhHiIlLqQ")
_FLOATS = frozenset("efd")
_TEXT = frozenset("uw")

# The machine format code of each type code on a little-endian machine with 32-bit wchar_t.
_MFORMAT = {"b": 1, "B": 0, "u": 20, "w": 20, "h": 4, "H": 2, "i": 8, "I": 6, "l": 12, "L": 10,
            "q": 12, "Q": 10, "e": 26, "f": 14, "d": 16, "Zf": 22, "Zd": 24}

# CPython's `mformat_descriptors`: the size, whether signed, and whether big-endian.
_MDESCR = ((1, 0, 0), (1, 1, 0), (2, 0, 0), (2, 0, 1), (2, 1, 0), (2, 1, 1), (4, 0, 0),
           (4, 0, 1), (4, 1, 0), (4, 1, 1), (8, 0, 0), (8, 0, 1), (8, 1, 0), (8, 1, 1),
           (4, 0, 0), (4, 0, 1), (8, 0, 0), (8, 0, 1), (4, 0, 0), (4, 0, 1), (8, 0, 0),
           (8, 0, 1), (8, 0, 0), (8, 0, 1), (16, 0, 0), (16, 0, 1), (2, 0, 0), (2, 0, 1))

# The struct code each machine format of floats and complex numbers decodes with.
_MFLOAT = {14: "f", 15: "f", 16: "d", 17: "d", 22: "Zf", 23: "Zf", 24: "Zd", 25: "Zd",
           26: "e", 27: "e"}

# The integer type code the reconstructor picks for a size and signedness: CPython keeps the
# last matching descriptor.
_MINT = {(1, 0): "B", (1, 1): "b", (2, 0): "H", (2, 1): "h", (4, 0): "I", (4, 1): "i",
         (8, 0): "Q", (8, 1): "q"}

_BAD_CODE = "bad typecode (must be b, B, u, w, h, H, i, I, l, L, q, Q, e, f, d, Zf or Zd)"
_U_DEPRECATED = "The 'u' type code is deprecated and will be removed in Python 3.16"
_RESIZE = "cannot resize an array that is exporting buffers"
_DELETE = object()
_MAX_BYTES = 1 << 32
_MAXSIZE = (1 << 63) - 1
_BLOCK = 64 * 1024

_get = _native.array_get
_set = _native.array_set
_append = _native.array_append
_insert = _native.array_insert
_pack_raw = _native.array_pack
_list = _native.array_list
_take = _native.array_take
_put = _native.array_put
_drop = _native.array_drop
_swap = _native.array_swap
_reverse = _native.array_reverse
_diff = _native.array_diff
_find = _native.array_find
_count = _native.array_count
_weak_new = _native.weak_new
_weak_get = _native.weak_get
_object_new = object.__new__
_object_init = object.__init__
_GenericAlias = type(list[int])
_builtin_list = list


def _tname(v):
    return type(v).__name__


def _index(v):
    """The int `v` stands for, as CPython's `PyNumber_Index` finds it."""
    if isinstance(v, int):
        return v
    f = getattr(type(v), "__index__", None)
    if f is None:
        raise TypeError("'%s' object cannot be interpreted as an integer" % _tname(v))
    r = f(v)
    if type(r) is int:
        return r
    if not isinstance(r, int):
        raise TypeError("__index__ returned non-int (type %s)" % _tname(r))
    import warnings
    warnings.warn("__index__ returned non-int (type %s).  The ability to return an instance "
                  "of a strict subclass of int is deprecated, and may be removed in a future "
                  "version of Python." % _tname(r), DeprecationWarning, stacklevel=3)
    return int(r)


def _slice_index(v):
    if isinstance(v, int):
        return v
    if getattr(type(v), "__index__", None) is None:
        raise TypeError("slice indices must be integers or have an __index__ method")
    return _index(v)


def _real(v):
    """The float or int that `v` converts to, as CPython's `PyFloat_AsDouble` reads it."""
    t = type(v)
    f = getattr(t, "__float__", None)
    if f is not None:
        r = f(v)
        if not isinstance(r, float):
            raise TypeError("%s.__float__ returned non-float (type %s)" % (t.__name__, _tname(r)))
        return float(r)
    if getattr(t, "__index__", None) is not None:
        return _index(v)
    raise TypeError("must be real number, not %s" % t.__name__)


def _convert(code, v):
    """The value `v` as the native encoder reads it, or the type error CPython raises."""
    if code in _INTS:
        return _index(v)
    if code in _FLOATS:
        return _real(v)
    if code in _TEXT:
        if not isinstance(v, str):
            raise TypeError("array item must be a unicode character, not %s" % _tname(v))
        if len(v) != 1:
            raise TypeError("array item must be a unicode character, not a string of length %d"
                            % len(v))
        return v
    f = getattr(type(v), "__complex__", None)
    if f is None:
        return _real(v)
    r = f(v)
    if not isinstance(r, complex):
        raise TypeError("__complex__ returned non-complex (type %s)" % _tname(r))
    return complex(r.real, r.imag)


def _pack(code, items):
    """The bytes of a list or tuple of values, raising the first error CPython would."""
    data = _pack_raw(code, items)
    if type(data) is bytes:
        return data
    items = _builtin_list(items)
    for j in range(data, len(items)):
        try:
            items[j] = _convert(code, items[j])
        except BaseException:
            # An earlier value may overflow first, as the native encoder checks it.
            _pack_raw(code, items[:j])
            raise
    data = _pack_raw(code, items)
    assert type(data) is bytes
    return data


def _make(code, data):
    """A new `array` of type code `code` over the bytearray `data`."""
    a = _object_new(array)
    a._c = code
    a._s = _SIZES[code]
    a._b = data
    a._x = None
    return a


def _bytes_of(buffer):
    """The bytes of a buffer whose items are single bytes."""
    if isinstance(buffer, (bytes, bytearray)):
        return buffer
    if isinstance(buffer, array):
        if buffer._s != 1:
            raise TypeError("a bytes-like object is required")
        return bytes(buffer._b)
    if isinstance(buffer, str):
        raise TypeError("a bytes-like object is required, not 'str'")
    try:
        m = memoryview(buffer)
    except TypeError:
        raise TypeError("a bytes-like object is required, not '%s'" % _tname(buffer)) from None
    with m:
        if m.itemsize != 1:
            raise TypeError("a bytes-like object is required")
        return m.tobytes()


def _alive(cell):
    v = _weak_get(cell)
    return v is not None and not v._released


def _wide(data):
    """The str of 'u' items, which may hold lone surrogates as wchar_t can."""
    try:
        return data.decode("utf-32-le", "surrogatepass")
    except UnicodeDecodeError:
        for k in range(0, len(data), 4):
            cp = int.from_bytes(data[k:k + 4], "little")
            if cp > 0x10FFFF:
                raise ValueError("character U+%x is not in range [U+0000; U+10ffff]"
                                 % cp) from None
        raise


def _compare(a, b, op):
    """CPython's `array_richcompare`: 0 to 5 select <, <=, ==, !=, >, >=."""
    if not isinstance(b, array):
        return NotImplemented
    n = len(a._b) // a._s
    m = len(b._b) // b._s
    if n != m and (op == 2 or op == 3):
        return op == 3
    k = _diff(a._b, a._c, b._b, b._c)
    if k >= n or k >= m:
        return (n < m, n <= m, n == m, n != m, n > m, n >= m)[op]
    if op == 2:
        return False
    if op == 3:
        return True
    x = _get(a._b, a._c, k)
    y = _get(b._b, b._c, k)
    if op == 0:
        return x < y
    if op == 1:
        return x <= y
    if op == 4:
        return x > y
    return x >= y


class array:
    """array(typecode [, initializer]) -> array

Return a new array whose items are restricted by typecode, and
initialized from the optional initializer value, which must be a list,
string or iterable over elements of the appropriate type.

Arrays represent basic values and behave very much like lists, except
the type of objects stored in them is constrained. The type is specified
at object creation time by using a type code, which is a string.
The following type codes are defined:

    Type code   C Type             Minimum size in bytes
    'b'         signed integer     1
    'B'         unsigned integer   1
    'u'         Unicode character  2 (see note)
    'h'         signed integer     2
    'H'         unsigned integer   2
    'i'         signed integer     2
    'I'         unsigned integer   2
    'l'         signed integer     4
    'L'         unsigned integer   4
    'q'         signed integer     8 (see note)
    'Q'         unsigned integer   8 (see note)
    'e'         16-bit IEEE floats 2
    'f'         floating-point     4
    'd'         floating-point     8
    'Zf'        float complex      8
    'Zd'        double complex     16

NOTE: The 'u' typecode corresponds to Python's unicode character. On
narrow builds this is 2-bytes on wide builds this is 4-bytes.

NOTE: The 'q' and 'Q' type codes are only available if the platform
C compiler used to build Python supports 'long long', or, on Windows,
'__int64'.

Methods:

append() -- append a new item to the end of the array
buffer_info() -- return information giving the current memory info
byteswap() -- byteswap all the items of the array
count() -- return number of occurrences of an object
extend() -- extend array by appending multiple elements from an iterable
fromfile() -- read items from a file object
fromlist() -- append items from the list
frombytes() -- append items from the string
index() -- return index of first occurrence of an object
insert() -- insert a new item into the array at a provided position
pop() -- remove and return item (default last)
remove() -- remove first occurrence of an object
reverse() -- reverse the order of the items in the array
tofile() -- write all items to a file object
tolist() -- return the array converted to an ordinary list
tobytes() -- return the array converted to a string

Attributes:

typecode -- the typecode character used to create the array
itemsize -- the length in bytes of one array item
"""

    # The type code, the item size, the items, and the weak cells of exported memoryviews
    # (None while nothing was exported).
    __slots__ = ("_c", "_s", "_b", "_x", "__weakref__")

    def __new__(cls, *args, **kwargs):
        if kwargs and (cls is array or cls.__init__ is _object_init):
            raise TypeError("array.array() takes no keyword arguments")
        if not args:
            raise TypeError("array() takes at least 1 argument (0 given)")
        if len(args) > 2:
            raise TypeError("array() takes at most 2 arguments (%d given)" % len(args))
        typecode = args[0]
        if not isinstance(typecode, str):
            raise TypeError("array() argument 1 must be str, not %s" % _tname(typecode))
        code = _CODES.get(typecode)
        if code is None:
            raise ValueError(_BAD_CODE)
        if code == "u":
            import warnings
            warnings.warn(_U_DEPRECATED, DeprecationWarning, stacklevel=2)
        self = _object_new(cls)
        self._c = code
        self._s = _SIZES[code]
        self._b = bytearray()
        self._x = None
        if len(args) == 2:
            self._fill(args[1])
        return self

    def _fill(self, init):
        code = self._c
        text = code in _TEXT
        if not text:
            if isinstance(init, str):
                raise TypeError("cannot use a str to initialize an array with typecode '%s'"
                                % code)
            if isinstance(init, array) and init._c in _TEXT:
                raise TypeError("cannot use a unicode array to initialize an array with "
                                "typecode '%s'" % code)
        if isinstance(init, (list, tuple)):
            self._b = bytearray(_pack(code, init))
        elif isinstance(init, (bytes, bytearray)):
            self.frombytes(init)
        elif text and isinstance(init, str):
            self._b = bytearray(init.encode("utf-32-le", "surrogatepass"))
        elif isinstance(init, array) and init._c == code:
            self._b = bytearray(init._b)
        else:
            self._extend_iter(iter(init))

    def _resizable(self):
        """Raises BufferError while a memoryview of the items is alive."""
        x = self._x
        if x is None:
            return
        x[:] = [c for c in x if _alive(c)]
        if x:
            _native.gc_collect()
            x[:] = [c for c in x if _alive(c)]
        if x:
            raise BufferError(_RESIZE)
        self._x = None

    def _extend_list(self, items):
        data = _pack(self._c, items)
        if data:
            self._resizable()
            self._b += data

    def _extend_iter(self, iterable):
        items = []
        try:
            for v in iterable:
                items.append(v)
        except BaseException:
            self._extend_partial(items)
            raise
        self._extend_partial(items)

    def _extend_partial(self, items):
        # CPython appends item by item, so the items before a bad one stay appended.
        try:
            self._extend_list(items)
        except BaseException:
            for v in items:
                self.append(v)
            raise

    @property
    def typecode(self):
        """the typecode character used to create the array"""
        return self._c

    @property
    def itemsize(self):
        """the size, in bytes, of one array item"""
        return self._s

    def append(self, v, /):
        """Append new value v to the end of the array."""
        if self._x is None and _append(self._b, self._c, v) is not False:
            return
        self._extend_list([v])

    def buffer_info(self):
        """Return a tuple (address, length) giving the current memory address and the length
in items of the buffer used to hold array's contents."""
        return (id(self._b) if self._b else 0, len(self._b) // self._s)

    def byteswap(self):
        """Byteswap all items of the array."""
        _swap(self._b, self._c)

    def clear(self):
        """Remove all items from the array."""
        if self._b:
            self._resizable()
            del self._b[:]

    def __copy__(self):
        """Return a copy of the array."""
        return _make(self._c, bytearray(self._b))

    def __deepcopy__(self, unused, /):
        """Return a copy of the array."""
        return _make(self._c, bytearray(self._b))

    def count(self, v, /):
        """Return number of occurrences of v in the array."""
        r = _count(self._b, self._c, v)
        if r is None:
            r = 0
            for x in _list(self._b, self._c):
                if x == v:
                    r += 1
        return r

    def extend(self, bb, /):
        """Append items to the end of the array."""
        if isinstance(bb, array):
            if bb._c != self._c:
                raise TypeError("can only extend with array of same kind")
            if bb._b:
                self._resizable()
                # `a.extend(a)` copies first, since a bytearray refuses to grow by itself.
                self._b += bytes(bb._b) if bb is self else bb._b
            return
        if type(bb) is list or type(bb) is tuple:
            self._extend_partial(bb)
            return
        self._extend_iter(iter(bb))

    def frombytes(self, buffer, /):
        """Appends items from the string, interpreting it as an array of machine values, as
if it had been read from a file using the fromfile() method."""
        data = _bytes_of(buffer)
        if len(data) % self._s:
            raise ValueError("bytes length not a multiple of item size")
        if data:
            self._resizable()
            self._b += data

    def fromfile(self, f, n, /):
        """Read n objects from the file object f and append them to the end of the array."""
        n = _index(n)
        if n < 0:
            raise ValueError("n cannot be negative")
        nbytes = n * self._s
        b = f.read(nbytes)
        if not isinstance(b, bytes):
            raise TypeError("read() didn't return bytes")
        self.frombytes(b)
        if len(b) != nbytes:
            raise EOFError("read() didn't return enough bytes")

    def fromlist(self, list, /):
        """Append items to array from list."""
        if not isinstance(list, _builtin_list):
            raise TypeError("arg must be list")
        self._extend_list(list)

    def fromunicode(self, ustr, /):
        """Extends this array with data from the unicode string ustr."""
        if not isinstance(ustr, str):
            raise TypeError("fromunicode() argument must be str, not %s" % _tname(ustr))
        if self._c not in _TEXT:
            raise ValueError("fromunicode() may only be called on unicode type arrays "
                             "('u' or 'w')")
        if ustr:
            data = ustr.encode("utf-32-le", "surrogatepass")
            self._resizable()
            self._b += data

    def index(self, v, start=0, stop=_MAXSIZE, /):
        """Return index of first occurrence of v in the array."""
        start = _slice_index(start)
        stop = _slice_index(stop)
        n = len(self._b) // self._s
        if start < 0:
            start = max(start + n, 0)
        if stop < 0:
            stop = max(stop + n, 0)
        start = min(start, n)
        stop = min(stop, n)
        r = _find(self._b, self._c, v, start, stop)
        if r is None:
            r = -1
            for i in range(start, stop):
                if i < len(self._b) // self._s and _get(self._b, self._c, i) == v:
                    r = i
                    break
        if r < 0:
            raise ValueError("array.index(x): x not in array")
        return r

    def insert(self, i, v, /):
        """Insert a new item v into the array before position i."""
        i = _index(i)
        if self._x is None and _insert(self._b, self._c, i, v) is not False:
            return
        data = _pack(self._c, [v])
        self._resizable()
        n = len(self._b) // self._s
        i = max(i + n, 0) if i < 0 else min(i, n)
        at = i * self._s
        self._b[at:at] = data

    def pop(self, i=-1, /):
        """Return the i-th element and delete it from the array."""
        i = _index(i)
        n = len(self._b) // self._s
        if n == 0:
            raise IndexError("pop from empty array")
        if i < 0:
            i += n
        if not 0 <= i < n:
            raise IndexError("pop index out of range")
        v = _get(self._b, self._c, i)
        self._resizable()
        s = self._s
        del self._b[i * s:(i + 1) * s]
        return v

    def remove(self, v, /):
        """Remove the first occurrence of v in the array."""
        n = len(self._b) // self._s
        i = _find(self._b, self._c, v, 0, n)
        if i is None:
            i = -1
            for k, x in enumerate(_list(self._b, self._c)):
                if x == v:
                    i = k
                    break
        if i < 0:
            raise ValueError("array.remove(x): x not in array")
        self._resizable()
        s = self._s
        del self._b[i * s:(i + 1) * s]

    def reverse(self):
        """Reverse the order of the items in the array."""
        _reverse(self._b, self._s)

    def tobytes(self):
        """Convert the array to an array of machine values and return the bytes
representation."""
        return bytes(self._b)

    def tofile(self, f, /):
        """Write all items (as machine values) to the file object f."""
        b = self._b
        for at in range(0, len(b), _BLOCK):
            f.write(bytes(b[at:at + _BLOCK]))

    def tolist(self):
        """Convert array to an ordinary list with the same items."""
        return _list(self._b, self._c)

    def tounicode(self):
        """Convert the array to a unicode string."""
        c = self._c
        if c not in _TEXT:
            raise ValueError("tounicode() may only be called on unicode type arrays "
                             "('u' or 'w')")
        data = bytes(self._b)
        if c == "w":
            return data.decode("utf-32-le")
        return _wide(data)

    def __len__(self):
        return len(self._b) // self._s

    def __getitem__(self, index, /):
        if isinstance(index, int):
            return _get(self._b, self._c, index)
        if isinstance(index, slice):
            return self._slice(index)
        if getattr(type(index), "__index__", None) is None:
            raise TypeError("array indices must be integers")
        return _get(self._b, self._c, _index(index))

    def _slice(self, key):
        s = self._s
        start, stop, step = key.indices(len(self._b) // s)
        if step == 1:
            data = self._b[start * s:stop * s] if stop > start else bytearray()
            return _make(self._c, data)
        n = len(range(start, stop, step))
        return _make(self._c, _take(self._b, s, start, step if n > 1 else 1, n))

    def __setitem__(self, index, value, /):
        if isinstance(index, slice):
            self._store(index, value)
            return
        if not isinstance(index, int):
            if getattr(type(index), "__index__", None) is None:
                raise TypeError("array indices must be integers")
            index = _index(index)
        if _set(self._b, self._c, index, value) is not False:
            return
        value = _convert(self._c, value)
        if _set(self._b, self._c, index, value) is False:
            raise TypeError("array item has the wrong type")

    def __delitem__(self, index, /):
        if isinstance(index, slice):
            self._store(index, _DELETE)
            return
        if not isinstance(index, int):
            if getattr(type(index), "__index__", None) is None:
                raise TypeError("array indices must be integers")
            index = _index(index)
        s = self._s
        n = len(self._b) // s
        if index < 0:
            index += n
        if not 0 <= index < n:
            raise IndexError("array assignment index out of range")
        self._resizable()
        del self._b[index * s:(index + 1) * s]

    def _store(self, key, other):
        """CPython's `array_ass_subscr` for a slice: `other` is an array, or `_DELETE`."""
        s = self._s
        start, stop, step = key.indices(len(self._b) // s)
        length = len(range(start, stop, step))
        if other is _DELETE:
            needed = 0
        elif isinstance(other, array):
            if other is self:
                other = _make(self._c, bytearray(self._b))
            elif other._c != self._c:
                raise TypeError("bad argument type for built-in operation")
            needed = len(other._b) // s
        else:
            raise TypeError("can only assign array (not \"%s\") to array slice" % _tname(other))
        if (step > 0 and stop < start) or (step < 0 and stop > start):
            stop = start
        if needed == 0 or length != needed:
            self._resizable()
        if step == 1:
            self._b[start * s:stop * s] = b"" if other is _DELETE else other._b
        elif needed == 0:
            if length > 0:
                if step < 0:
                    start += step * (length - 1)
                    step = -step
                _drop(self._b, s, start, step if length > 1 else 1, length)
        elif needed != length:
            raise ValueError("attempt to assign array of size %d to extended slice of size %d"
                             % (needed, length))
        else:
            _put(self._b, s, start, step if length > 1 else 1, length, other._b)

    def __contains__(self, v, /):
        r = _find(self._b, self._c, v, 0, len(self._b) // self._s)
        if r is not None:
            return r >= 0
        for x in _list(self._b, self._c):
            if x == v:
                return True
        return False

    def __iter__(self):
        it = _object_new(arrayiterator)
        it._a = self
        it._i = 0
        return it

    def __add__(self, other, /):
        if not isinstance(other, array):
            if getattr(type(other), "__radd__", None) is not None:
                return NotImplemented
            raise TypeError("can only append array (not \"%s\") to array" % _tname(other))
        if other._c != self._c:
            raise TypeError("bad argument type for built-in operation")
        return _make(self._c, self._b + other._b)

    def __iadd__(self, other, /):
        if not isinstance(other, array):
            raise TypeError("can only extend array with array (not \"%s\")" % _tname(other))
        self.extend(other)
        return self

    def __mul__(self, n, /):
        if getattr(type(n), "__index__", None) is None:
            raise TypeError("can't multiply sequence by non-int of type '%s'" % _tname(n))
        n = _index(n)
        if n <= 0 or not self._b:
            return _make(self._c, bytearray())
        if len(self._b) * n > _MAX_BYTES:
            raise MemoryError
        return _make(self._c, self._b * n)

    __rmul__ = __mul__

    def __imul__(self, n, /):
        n = _index(n)
        if self._b and n != 1:
            if n > 0 and len(self._b) * n > _MAX_BYTES:
                raise MemoryError
            self._resizable()
            if n <= 0:
                del self._b[:]
            else:
                self._b *= n
        return self

    def __lt__(self, other, /):
        return _compare(self, other, 0)

    def __le__(self, other, /):
        return _compare(self, other, 1)

    def __eq__(self, other, /):
        return _compare(self, other, 2)

    def __ne__(self, other, /):
        return _compare(self, other, 3)

    def __gt__(self, other, /):
        return _compare(self, other, 4)

    def __ge__(self, other, /):
        return _compare(self, other, 5)

    __hash__ = None

    def __repr__(self):
        name = type(self).__name__
        if not self._b:
            return "%s('%s')" % (name, self._c)
        v = array.tounicode(self) if self._c in _TEXT else _list(self._b, self._c)
        return "%s('%s', %r)" % (name, self._c, v)

    def __reduce_ex__(self, value, /):
        """Return state information for pickling."""
        if not isinstance(value, int):
            raise TypeError("__reduce_ex__ argument should be an integer")
        d = getattr(self, "__dict__", None)
        code = self._c
        if value < 3:
            return (type(self), (code, _list(self._b, code)), d)
        return (_array_reconstructor, (type(self), code, _MFORMAT[code], bytes(self._b)), d)

    def __buffer__(self, flags, /):
        """Return a buffer object that exposes the underlying memory of the object."""
        v = memoryview(self._b)
        code = self._c
        v._fmt = "I" if code in _TEXT else code
        v._format = "w" if code in _TEXT else code
        v._itemsize = self._s
        v._n = len(self._b) // self._s
        if self._x is None:
            self._x = []
        self._x.append(_weak_new(v))
        return v

    def __release_buffer__(self, buffer, /):
        """Release the buffer object that exposes the underlying memory of the object."""
        x = self._x
        if x is not None:
            for k in range(len(x)):
                if _weak_get(x[k]) is buffer:
                    del x[k]
                    break
            if not x:
                self._x = None
        buffer.release()

    def __class_getitem__(cls, item, /):
        """See PEP 585"""
        return _GenericAlias(cls, item)


class arrayiterator:
    """The iterator of an `array.array`."""

    __slots__ = ("_a", "_i")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 'array.arrayiterator' instances")

    def __iter__(self):
        return self

    def __next__(self):
        a = self._a
        if a is not None:
            i = self._i
            if i < len(a._b) // a._s:
                self._i = i + 1
                return _get(a._b, a._c, i)
            self._a = None
        raise StopIteration

    def __reduce__(self):
        """Return state information for pickling."""
        if self._a is None:
            return (iter, ((),))
        return (iter, (self._a,), self._i)

    def __setstate__(self, state, /):
        """Set state information for unpickling."""
        index = _index(state)
        a = self._a
        if a is not None:
            self._i = min(max(index, 0), len(a._b) // a._s)


def _array_reconstructor(arraytype, typecode, mformat_code, items, /):
    """Internal. Used for pickling support."""
    if not isinstance(arraytype, type):
        raise TypeError("first argument must be a type object, not %s" % _tname(arraytype))
    if not issubclass(arraytype, array):
        raise TypeError("%s is not a subtype of array.array" % arraytype.__name__)
    if not isinstance(typecode, str):
        raise TypeError("_array_reconstructor() argument 2 must be str, not %s"
                        % _tname(typecode))
    if typecode not in _CODES:
        raise ValueError("second argument must be a valid type code")
    mformat_code = _index(mformat_code)
    if not 0 <= mformat_code < len(_MDESCR):
        raise ValueError("third argument must be a valid machine format code.")
    if not isinstance(items, bytes):
        raise TypeError("fourth argument should be bytes, not %s" % _tname(items))
    if mformat_code == _MFORMAT[typecode]:
        return array.__new__(arraytype, typecode, items)
    size, signed, big = _MDESCR[mformat_code]
    if len(items) % size:
        raise ValueError("string length not a multiple of item size")
    order = ">" if big else "<"
    if 18 <= mformat_code <= 21:
        width = "16" if mformat_code < 20 else "32"
        converted = items.decode("utf-" + width + ("-be" if big else "-le"))
    else:
        import struct
        f = _MFLOAT.get(mformat_code)
        if f is None:
            typecode = _MINT[size, signed]
            f = {1: "B", 2: "H", 4: "I", 8: "Q"}[size]
            f = f.lower() if signed else f
        width = struct.calcsize(order + f)
        converted = _builtin_list(struct.unpack(order + f * (len(items) // width), items))
    return array.__new__(arraytype, typecode, converted)


try:
    from collections.abc import MutableSequence as _MutableSequence
except ImportError:
    pass
else:
    _MutableSequence.register(array)
    del _MutableSequence

ArrayType = array
