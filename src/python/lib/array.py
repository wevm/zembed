"""Arrays of numbers of one C type, as CPython's `array` module."""
import struct as _struct

typecodes = "bBuwhHiIlLqQfd"

_SIZES = {"b": 1, "B": 1, "u": 4, "w": 4, "h": 2, "H": 2, "i": 4, "I": 4, "l": 8, "L": 8,
          "q": 8, "Q": 8, "f": 4, "d": 8}

_LONG = (-(1 << 63), (1 << 63) - 1, "Python int too large to convert to C long",
         "Python int too large to convert to C long")
_SHORT = (-(1 << 31), (1 << 31) - 1, "signed short integer is less than minimum",
          "signed short integer is greater than maximum")
_INT = (-(1 << 31), (1 << 31) - 1, "signed integer is less than minimum",
        "signed integer is greater than maximum")

# The range checks for each integer code, from the widest to the narrowest, as CPython's
# conversions report them.
_CHECKS = {
    "b": (_LONG, _SHORT, (-128, 127, "signed char is less than minimum", "signed char is greater than maximum")),
    "B": (_LONG, (0, 255, "unsigned byte integer is less than minimum", "unsigned byte integer is greater than maximum")),
    "h": (_LONG, _SHORT, (-32768, 32767, "signed short integer is less than minimum", "signed short integer is greater than maximum")),
    "H": (_LONG, _INT, (0, 65535, "unsigned short is less than minimum", "unsigned short is greater than maximum")),
    "i": (_LONG, _INT),
    "I": ((0, (1 << 64) - 1, "can't convert negative value to unsigned int", "Python int too large to convert to C unsigned long"),
          (0, (1 << 32) - 1, "can't convert negative value to unsigned int", "unsigned int is greater than maximum")),
    "l": (_LONG,),
    "L": ((0, (1 << 64) - 1, "can't convert negative value to unsigned int", "Python int too large to convert to C unsigned long"),),
    "q": ((-(1 << 63), (1 << 63) - 1, "int too big to convert", "int too big to convert"),),
    "Q": ((0, (1 << 64) - 1, "can't convert negative int to unsigned", "int too big to convert"),),
}


def _check(code, v):
    if code in "fd":
        if isinstance(v, (int, float)):
            return float(v)
        f = getattr(type(v), "__float__", None)
        if f is None:
            raise TypeError("must be real number, not %s" % type(v).__name__)
        return f(v)
    if code in "uw":
        if not isinstance(v, str) or len(v) != 1:
            raise TypeError("array item must be a unicode character, not %s" % type(v).__name__)
        return v
    if isinstance(v, float) or not hasattr(type(v), "__index__"):
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    v = v.__index__()
    for lo, hi, below, above in _CHECKS[code]:
        if v < lo:
            raise OverflowError(below)
        if v > hi:
            raise OverflowError(above)
    return v


class array:
    def __init__(self, typecode, initializer=None):
        if not isinstance(typecode, str) or len(typecode) != 1:
            raise TypeError("array() argument 1 must be a unicode character, not %s" % type(typecode).__name__)
        if typecode not in _SIZES:
            raise ValueError("bad typecode (must be b, B, u, w, h, H, i, I, l, L, q, Q, f or d)")
        self._code = typecode
        self._v = []
        if initializer is None:
            return
        if isinstance(initializer, str):
            if typecode not in "uw":
                raise TypeError("cannot use a str to initialize an array with typecode '%s'" % typecode)
            self._v = list(initializer)
        elif isinstance(initializer, (bytes, bytearray)):
            self.frombytes(initializer)
        elif isinstance(initializer, array):
            if initializer._code in "uw" and typecode not in "uw":
                raise TypeError("cannot use a unicode array to initialize an array with typecode '%s'" % typecode)
            self.extend(initializer._v)
        else:
            self.extend(initializer)

    @property
    def typecode(self):
        return self._code

    @property
    def itemsize(self):
        return _SIZES[self._code]

    def _fmt(self, n):
        c = self._code
        if c in "uw":
            c = "I"
        return "<%d%s" % (n, c)

    def tobytes(self):
        v = [ord(x) for x in self._v] if self._code in "uw" else self._v
        return _struct.pack(self._fmt(len(v)), *v)

    def __bytes__(self):
        return self.tobytes()

    def frombytes(self, data):
        data = bytes(data)
        size = _SIZES[self._code]
        if len(data) % size:
            raise ValueError("bytes length not a multiple of item size")
        v = list(_struct.unpack(self._fmt(len(data) // size), data))
        if self._code in "uw":
            v = [chr(x) for x in v]
        self._v.extend(v)

    def tolist(self):
        return list(self._v)

    def fromlist(self, items):
        if not isinstance(items, list):
            raise TypeError("arg must be list")
        new = [_check(self._code, x) for x in items]
        self._v.extend(new)

    def tounicode(self):
        if self._code not in "uw":
            raise ValueError("tounicode() may only be called on unicode type arrays ('u' or 'w')")
        return "".join(self._v)

    def fromunicode(self, s):
        if self._code not in "uw":
            raise ValueError("fromunicode() may only be called on unicode type arrays ('u' or 'w')")
        self._v.extend(s)

    def append(self, x):
        self._v.append(_check(self._code, x))

    def extend(self, items):
        if isinstance(items, array):
            if items._code != self._code:
                raise TypeError("can only extend with array of same kind")
            self._v.extend(items._v)
            return
        for x in items:
            self._v.append(_check(self._code, x))

    def insert(self, i, x):
        self._v.insert(i, _check(self._code, x))

    def pop(self, i=-1):
        if not self._v:
            raise IndexError("pop from empty array")
        try:
            return self._v.pop(i)
        except IndexError:
            raise IndexError("pop index out of range") from None

    def remove(self, x):
        try:
            self._v.remove(x)
        except ValueError:
            raise ValueError("array.remove(x): x not in array") from None

    def index(self, x, start=0, stop=None):
        try:
            if stop is None:
                return self._v.index(x, start)
            return self._v.index(x, start, stop)
        except ValueError:
            raise ValueError("array.index(x): x not in array") from None

    def count(self, x):
        return self._v.count(x)

    def reverse(self):
        self._v.reverse()

    def byteswap(self):
        size = _SIZES[self._code]
        data = self.tobytes()
        out = bytearray()
        for k in range(0, len(data), size):
            out += data[k:k + size][::-1]
        self._v = []
        self.frombytes(out)

    def buffer_info(self):
        return (id(self), len(self._v))

    def __len__(self):
        return len(self._v)

    def __iter__(self):
        return iter(self._v)

    def __contains__(self, x):
        return x in self._v

    def __getitem__(self, i):
        if isinstance(i, slice):
            r = array(self._code)
            r._v = self._v[i]
            return r
        try:
            return self._v[i]
        except IndexError:
            raise IndexError("array index out of range") from None
        except TypeError:
            raise TypeError("array indices must be integers") from None

    def __setitem__(self, i, x):
        if isinstance(i, slice):
            if not isinstance(x, array):
                raise TypeError("can only assign array (not \"%s\") to array slice" % type(x).__name__)
            if x._code != self._code:
                raise TypeError("bad argument type for built-in operation")
            self._v[i] = list(x._v)
            return
        try:
            self._v[i] = _check(self._code, x)
        except IndexError:
            raise IndexError("array assignment index out of range") from None

    def __delitem__(self, i):
        try:
            del self._v[i]
        except IndexError:
            raise IndexError("array assignment index out of range") from None

    def __add__(self, other):
        if not isinstance(other, array):
            raise TypeError("can only append array (not \"%s\") to array" % type(other).__name__)
        if other._code != self._code:
            raise TypeError("bad argument type for built-in operation")
        r = array(self._code)
        r._v = self._v + other._v
        return r

    def __iadd__(self, other):
        if not isinstance(other, array):
            raise TypeError("can only extend array with array (not \"%s\")" % type(other).__name__)
        self.extend(other)
        return self

    def __mul__(self, n):
        r = array(self._code)
        r._v = self._v * n
        return r

    __rmul__ = __mul__

    def __imul__(self, n):
        self._v *= n
        return self

    def __eq__(self, other):
        if isinstance(other, array):
            return self._v == other._v
        return NotImplemented

    def __ne__(self, other):
        if isinstance(other, array):
            return self._v != other._v
        return NotImplemented

    def __lt__(self, other):
        if isinstance(other, array):
            return self._v < other._v
        return NotImplemented

    def __le__(self, other):
        if isinstance(other, array):
            return self._v <= other._v
        return NotImplemented

    def __gt__(self, other):
        if isinstance(other, array):
            return self._v > other._v
        return NotImplemented

    def __ge__(self, other):
        if isinstance(other, array):
            return self._v >= other._v
        return NotImplemented

    __hash__ = None

    def __repr__(self):
        if not self._v:
            return "array('%s')" % self._code
        if self._code in "uw":
            return "array('%s', %r)" % (self._code, "".join(self._v))
        return "array('%s', %r)" % (self._code, self._v)

    def __copy__(self):
        return array(self._code, self)

    def __deepcopy__(self, memo):
        return array(self._code, self)

    def __reduce_ex__(self, protocol):
        return (array, (self._code, self._v))


array.__module__ = "array"
ArrayType = array
