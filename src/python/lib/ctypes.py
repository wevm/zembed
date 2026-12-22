"""C data types and their sizes, as CPython's `ctypes` module, without foreign calls.

The machine runs no machine code and loads no shared library, so this module keeps only the
fixed-size simple types, `sizeof` and `alignment`, with CPython's sizes on x86_64 Linux.
pandas imports it unconditionally, and numpy reads `c_void_p` and the integer types from it.
`CDLL`, pointers, arrays, structures and `cast` need addresses, so they are absent. A module
of this name on `sys.path` replaces it."""

import struct as _struct

__all__ = ["ArgumentError", "alignment", "sizeof"]

_missing = object()


class ArgumentError(Exception):
    pass


ArgumentError.__module__ = "ctypes"


def _int_value(cls, value):
    """`value` wrapped to the C integer of `cls`, as CPython stores it without a check."""
    if not isinstance(value, int):
        index = getattr(type(value), "__index__", None)
        if index is None:
            raise TypeError("'%s' object cannot be interpreted as an integer"
                            % type(value).__name__)
        value = index(value)
    bits = cls._size_ * 8
    value &= (1 << bits) - 1
    if cls._type_.islower() and value >= 1 << (bits - 1):
        value -= 1 << bits
    return value


def _convert(cls, value):
    """The value an instance of `cls` holds for `value`, or a TypeError as CPython's."""
    code = cls._type_
    if code == "?":
        return bool(value)
    if code in "fdg":
        if not isinstance(value, (int, float)) and getattr(type(value), "__float__", None) is None:
            raise TypeError("must be real number, not %s" % type(value).__name__)
        if code == "f":
            return _struct.unpack("f", _struct.pack("f", float(value)))[0]
        return float(value)
    if code == "c":
        if isinstance(value, (bytes, bytearray)) and len(value) == 1:
            return bytes(value)
        if isinstance(value, int) and 0 <= value < 256:
            return bytes((value,))
        what = type(value).__name__
        if isinstance(value, (bytes, bytearray)):
            what = "%s of length %d" % (what, len(value))
        raise TypeError("one character bytes, bytearray, or an integer in range(256) "
                        "expected, not %s" % what)
    if code == "u":
        if isinstance(value, str) and len(value) == 1:
            return value
        if isinstance(value, str):
            raise TypeError("a unicode character expected, not a string of length %d"
                            % len(value))
        raise TypeError("a unicode character expected, not instance of %s"
                        % type(value).__name__)
    if code == "P":
        if value is None:
            return None
        if not isinstance(value, int):
            raise TypeError("cannot be converted to pointer")
        return _int_value(c_ulong, value) or None
    return _int_value(cls, value)


class _SimpleCData:
    """A C value of a fixed-size simple type."""

    _type_ = "i"
    _size_ = 4
    _align_ = 4
    _default_ = 0

    def __init__(self, value=_missing):
        self.value = type(self)._default_ if value is _missing else value

    @property
    def value(self):
        """The value as a Python object."""
        return self._value

    @value.setter
    def value(self, value):
        self._value = _convert(type(self), value)

    def __bool__(self):
        return bool(self._value)

    def __repr__(self):
        cls = type(self)
        # A subclass of a simple type prints as a plain object, as CPython's `Simple_repr`.
        if cls.__bases__[0] is not _SimpleCData:
            return "<%s object at %#x>" % (cls.__name__, id(self))
        return "%s(%r)" % (cls.__name__, self._value)


_SimpleCData.__module__ = "_ctypes"


def _simple(name, code, size, default=0):
    """The simple type `name` of struct code `code` and `size` bytes, aligned to its size."""
    cls = type(name, (_SimpleCData,), {"_type_": code, "_size_": size,
                                       "_align_": size, "_default_": default})
    cls.__module__ = "ctypes"
    return cls


c_bool = _simple("c_bool", "?", 1, False)
c_char = _simple("c_char", "c", 1, b"\0")
c_wchar = _simple("c_wchar", "u", 4, "\0")
c_byte = _simple("c_byte", "b", 1)
c_ubyte = _simple("c_ubyte", "B", 1)
c_short = _simple("c_short", "h", 2)
c_ushort = _simple("c_ushort", "H", 2)
c_int = _simple("c_int", "i", 4)
c_uint = _simple("c_uint", "I", 4)
c_long = _simple("c_long", "l", 8)
c_ulong = _simple("c_ulong", "L", 8)
c_float = _simple("c_float", "f", 4, 0.0)
c_double = _simple("c_double", "d", 8, 0.0)
c_longdouble = _simple("c_longdouble", "g", 16, 0.0)
c_void_p = _simple("c_void_p", "P", 8, None)
# A long and a long long have the same size here, so CPython binds one class to both names.
c_longlong = c_ssize_t = c_int64 = c_time_t = c_long
c_ulonglong = c_size_t = c_uint64 = c_ulong
c_int8 = c_byte
c_uint8 = c_ubyte
c_int16 = c_short
c_uint16 = c_ushort
c_int32 = c_int
c_uint32 = c_uint
c_voidp = c_void_p


def _layout(obj_or_type):
    cls = obj_or_type if isinstance(obj_or_type, type) else type(obj_or_type)
    if not issubclass(cls, _SimpleCData):
        raise TypeError("this type has no size")
    return cls


def sizeof(obj_or_type, /):
    """Return the size in bytes of a C instance."""
    return _layout(obj_or_type)._size_


def alignment(obj_or_type, /):
    """Return the alignment requirements of a C instance."""
    return _layout(obj_or_type)._align_
