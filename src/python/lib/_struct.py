"""Functions to convert between Python values and C structs, as CPython's `_struct` module.

A format compiles natively in `nat_struct.zig`, which also packs and unpacks the bytes.
Sizes and alignment follow CPython on x86_64 Linux. This module checks the arguments and
converts values that define `__index__`, `__float__` or `__complex__` before packing.
"""
import _native


class error(Exception):
    pass


error.__module__ = "struct"


def _format_key(format):
    if isinstance(format, bytes):
        return format.decode("latin-1")
    return format


def _exports(buffer):
    """Whether the buffer argument exports its memory, as a memoryview, an array or a C type."""
    return isinstance(buffer, memoryview) or getattr(type(buffer), "__buffer__", None) is not None


def _buffer(buffer):
    """The bytes of a readable buffer argument: any object that exports its memory."""
    if isinstance(buffer, (bytes, bytearray)):
        return buffer
    if _exports(buffer):
        return memoryview(buffer).tobytes()
    raise TypeError("a bytes-like object is required, not '%s'" % type(buffer).__name__)


def _index(v):
    if isinstance(v, int):
        return v
    index = getattr(type(v), "__index__", None)
    if index is None:
        raise TypeError("'%s' object cannot be interpreted as an integer" % type(v).__name__)
    r = index(v)
    if not isinstance(r, int):
        raise TypeError("%s.__index__() must return an int, not %s"
                        % (type(v).__name__, type(r).__name__))
    return r


def _as_float(v, what):
    if isinstance(v, (int, float)):
        return v
    try:
        if getattr(type(v), "__float__", None) is None and \
                getattr(type(v), "__index__", None) is None:
            raise TypeError
        return float(v)
    except Exception:
        raise error("required argument is not a %s" % what) from None


def _as_complex(v):
    if isinstance(v, (int, float, complex)):
        return v
    try:
        if getattr(type(v), "__complex__", None) is not None:
            return complex(v)
        return _as_float(v, "complex")
    except Exception:
        raise error("required argument is not a complex") from None


def _convert(kinds, values):
    """The values with each one that needs a Python conversion converted for its code."""
    out = list(values)
    for i in range(len(out)):
        k = kinds[i]
        v = out[i]
        if k in "spc":
            continue
        if k == "?":
            out[i] = True if v else False
        elif k in "efd":
            out[i] = _as_float(v, "float")
        elif k in "FD":
            out[i] = _as_complex(v)
        elif not isinstance(v, int):
            if getattr(type(v), "__index__", None) is None:
                raise error("required argument is not an integer")
            out[i] = _index(v)
    return tuple(out)


class Struct:
    """Struct(format)

    Create a compiled struct object.
    """

    def __init__(self, format):
        if isinstance(format, bytes):
            format = format.decode("latin-1")
        elif not isinstance(format, str):
            raise TypeError("Struct() argument 1 must be a str or bytes object, not %s"
                            % type(format).__name__)
        self._codes, self._size, self._len = _native.struct_compile(error, format)
        self._format = format
        self._kinds = None

    @property
    def format(self):
        """struct format string"""
        return self._format

    @property
    def size(self):
        """struct size in bytes"""
        return self._size

    def __repr__(self):
        return "%s(%r)" % (type(self).__name__, self._format)

    def _pack(self, values, target, offset):
        r = _native.struct_pack(error, self._codes, self._size, values, target, offset)
        if r is False:
            if self._kinds is None:
                self._kinds = _native.struct_kinds(self._codes)
            values = _convert(self._kinds, values)
            r = _native.struct_pack(error, self._codes, self._size, values, target, offset)
        return r

    def pack(self, *values):
        """Pack values and return the packed bytes."""
        if len(values) != self._len:
            raise error("pack expected %d items for packing (got %d)" % (self._len, len(values)))
        return self._pack(values, None, 0)

    def pack_into(self, buffer, offset, /, *values):
        """Pack values and write the packed bytes into the buffer."""
        self._pack_into(buffer, offset, values, 1)

    def _pack_into(self, buffer, offset, values, argno):
        # A writable export, such as a memoryview with an offset or an array, takes the bytes
        # through a byte view of its memory.
        target = buffer
        if not isinstance(buffer, bytearray):
            view = memoryview(buffer) if _exports(buffer) else None
            if view is None or view.readonly:
                raise TypeError("pack_into() argument %d must be read-write bytes-like object, "
                                "not %s" % (argno, type(buffer).__name__))
            target = view.cast("B")
        offset = _index(offset)
        if len(values) != self._len:
            raise error("pack_into expected %d items for packing (got %d)"
                        % (self._len, len(values)))
        size = self._size
        n = len(target)
        if offset < 0:
            if offset + size > 0:
                raise error("no space to pack %d bytes at offset %d" % (size, offset))
            if offset + n < 0:
                raise error("offset %d out of range for %d-byte buffer" % (offset, n))
            offset += n
        if n - offset < size:
            raise error("pack_into requires a buffer of at least %d bytes for packing %d bytes "
                        "at offset %d (actual buffer size is %d)"
                        % (size + offset, size, offset, n))
        if target is buffer:
            self._pack(values, buffer, offset)
        else:
            target[offset:offset + size] = self._pack(values, None, 0)

    def unpack(self, buffer, /):
        """Return a tuple containing unpacked values."""
        buffer = _buffer(buffer)
        if len(buffer) != self._size:
            raise error("unpack requires a buffer of %d bytes" % self._size)
        return _native.struct_unpack(self._codes, self._len, buffer, 0)

    def unpack_from(self, buffer, offset=0):
        """Return a tuple containing unpacked values."""
        buffer = _buffer(buffer)
        offset = _index(offset)
        size = self._size
        n = len(buffer)
        if offset < 0:
            if offset + size > 0:
                raise error("not enough data to unpack %d bytes at offset %d" % (size, offset))
            if offset + n < 0:
                raise error("offset %d out of range for %d-byte buffer" % (offset, n))
            offset += n
        if n - offset < size:
            raise error("unpack_from requires a buffer of at least %d bytes for unpacking %d "
                        "bytes at offset %d (actual buffer size is %d)"
                        % (size + offset, size, offset, n))
        return _native.struct_unpack(self._codes, self._len, buffer, offset)

    def iter_unpack(self, buffer, /):
        """Return an iterator yielding tuples."""
        if self._size == 0:
            raise error("cannot iteratively unpack with a struct of length 0")
        buffer = _buffer(buffer)
        if len(buffer) % self._size:
            raise error("iterative unpacking requires a buffer of a multiple of %d bytes"
                        % self._size)
        return unpack_iterator(self, buffer)

    def __sizeof__(self):
        return 56 + 32 * (len(self._codes) // 25 + 1)


class unpack_iterator:
    """The iterator `iter_unpack` returns."""

    def __init__(self, s, buffer):
        self._s = s
        self._buffer = buffer
        self._index = 0

    def __iter__(self):
        return self

    def __next__(self):
        s = self._s
        if s is None:
            raise StopIteration
        if self._index >= len(self._buffer):
            self._s = None
            self._buffer = None
            raise StopIteration
        r = _native.struct_unpack(s._codes, s._len, self._buffer, self._index)
        self._index += s._size
        return r

    def __length_hint__(self):
        if self._s is None:
            return 0
        return (len(self._buffer) - self._index) // self._s._size


unpack_iterator.__module__ = "_struct"

_cache = {}


def _struct(format):
    key = _format_key(format)
    try:
        return _cache[key]
    except (KeyError, TypeError):
        pass
    s = Struct(key)
    if len(_cache) >= 100:
        _cache.clear()
    _cache[key] = s
    return s


def _clearcache():
    """Clear the internal cache."""
    _cache.clear()


def calcsize(format, /):
    """Return size in bytes of the struct described by the format string."""
    return _struct(format)._size


def pack(format, /, *values):
    """Return a bytes object containing the values packed according to the format string."""
    # A cached format of plain values packs in one native call, as a pickle's opcodes do.
    st = _cache.get(format) if type(format) is str else None
    if st is None or len(values) != st._len:
        return _struct(format).pack(*values)
    r = _native.struct_pack(error, st._codes, st._size, values, None, 0)
    return st._pack(values, None, 0) if r is False else r


def pack_into(format, buffer, offset, /, *values):
    """Pack values according to the format string and write them into the buffer."""
    return _struct(format)._pack_into(buffer, offset, values, 2)


def unpack(format, buffer, /):
    """Return a tuple containing values unpacked according to the format string."""
    st = _cache.get(format) if type(format) is str else None
    if st is None or type(buffer) is not bytes or len(buffer) != st._size:
        return _struct(format).unpack(buffer)
    return _native.struct_unpack(st._codes, st._len, buffer, 0)


def unpack_from(format, /, buffer, offset=0):
    """Return a tuple containing values unpacked according to the format string."""
    return _struct(format).unpack_from(buffer, offset)


def iter_unpack(format, buffer, /):
    """Return an iterator yielding tuples unpacked from the buffer."""
    return _struct(format).iter_unpack(buffer)
