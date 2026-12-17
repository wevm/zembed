"""Conversion between Python values and C structs packed in bytes, as CPython's `struct`."""
import _native


class error(Exception):
    pass


error.__module__ = "struct"

# Each code: (native size, native alignment, standard size, kind). Kinds: i signed, u
# unsigned, f float, c char, s string, p Pascal string, ? bool, x pad, P pointer.
_CODES = {
    "x": (1, 1, 1, "x"), "c": (1, 1, 1, "c"), "b": (1, 1, 1, "i"), "B": (1, 1, 1, "u"),
    "?": (1, 1, 1, "?"), "h": (2, 2, 2, "i"), "H": (2, 2, 2, "u"), "i": (4, 4, 4, "i"),
    "I": (4, 4, 4, "u"), "l": (8, 8, 4, "i"), "L": (8, 8, 4, "u"), "q": (8, 8, 8, "i"),
    "Q": (8, 8, 8, "u"), "n": (8, 8, 0, "i"), "N": (8, 8, 0, "u"), "e": (2, 2, 2, "f"),
    "f": (4, 4, 4, "f"), "d": (8, 8, 8, "f"), "s": (1, 1, 1, "s"), "p": (1, 1, 1, "p"),
    "P": (8, 8, 0, "P"),
}


def _parse(fmt):
    if isinstance(fmt, (bytes, bytearray)):
        fmt = fmt.decode("latin-1")
    if not isinstance(fmt, str):
        raise TypeError("Struct() argument 1 must be a str or bytes object, not %s" % type(fmt).__name__)
    native = True
    little = True
    i = 0
    if fmt and fmt[0] in "@=<>!":
        c = fmt[0]
        native = c == "@"
        little = c in "@=<"
        i = 1
    items = []
    offset = 0
    n = len(fmt)
    while i < n:
        c = fmt[i]
        if c.isspace():
            i += 1
            continue
        count = None
        if c.isdigit():
            j = i
            while j < n and fmt[j].isdigit():
                j += 1
            count = int(fmt[i:j])
            i = j
            if i == n:
                raise error("repeat count given without format specifier")
            c = fmt[i]
        if c not in _CODES:
            raise error("bad char in struct format")
        nsize, nalign, ssize, kind = _CODES[c]
        if not native and ssize == 0:
            raise error("bad char in struct format")
        size = nsize if native else ssize
        if native:
            offset = (offset + nalign - 1) // nalign * nalign
        if kind in "sp":
            k = 1 if count is None else count
            items.append((c, kind, offset, k, 1))
            offset += k
        elif kind == "x":
            offset += 1 if count is None else count
        else:
            k = 1 if count is None else count
            for _ in range(k):
                items.append((c, kind, offset, size, 0))
                offset += size
        i += 1
    return items, offset, little


def calcsize(fmt):
    return _parse(fmt)[1]


def _int_of(v, c):
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, int):
        return v
    idx = getattr(type(v), "__index__", None)
    if idx is None:
        raise error("required argument is not an integer")
    return idx(v)


def _pack_into(items, little, buf, offset, values):
    order = "little" if little else "big"
    vi = 0
    for c, kind, off, size, is_str in items:
        v = values[vi]
        vi += 1
        at = offset + off
        if kind == "s" or kind == "p":
            if not isinstance(v, (bytes, bytearray)):
                raise error("argument for '%s' must be a bytes object" % c)
            data = bytes(v)
            if kind == "p":
                m = min(len(data), size - 1, 255) if size > 0 else 0
                chunk = bytes([m]) + data[:m] if size > 0 else b""
            else:
                chunk = data[:size]
            buf[at:at + len(chunk)] = chunk
            for k in range(len(chunk), size):
                buf[at + k] = 0
        elif kind == "c":
            if not isinstance(v, (bytes, bytearray)) or len(v) != 1:
                raise error("char format requires a bytes object of length 1")
            buf[at] = v[0]
        elif kind == "?":
            buf[at] = 1 if v else 0
        elif kind == "f":
            if not isinstance(v, (int, float)):
                f = getattr(type(v), "__float__", None)
                if f is None:
                    raise error("required argument is not a float")
                v = f(v)
            bits = _native.float_bits(float(v), size) & ((1 << (8 * size)) - 1)
            buf[at:at + size] = bits.to_bytes(size, order)
        else:
            v = _int_of(v, c)
            bits = 8 * size
            if kind == "i" or (kind == "P" and v < 0):
                lo = -(1 << (bits - 1))
                hi = (1 << (bits - 1)) - 1
                if v < lo or v > hi:
                    if size == 1:
                        raise error("byte format requires %d <= number <= %d" % (lo, hi))
                    if c == "h":
                        raise error("short format requires %d <= number <= %d" % (lo, hi))
                    raise error("'%s' format requires %d <= number <= %d" % (c, lo, hi))
                v &= (1 << bits) - 1
            else:
                hi = (1 << bits) - 1
                if v < 0 or v > hi:
                    if size == 1:
                        raise error("ubyte format requires 0 <= number <= %d" % hi)
                    if c == "H":
                        raise error("ushort format requires 0 <= number <= %d" % hi)
                    raise error("'%s' format requires 0 <= number <= %d" % (c, hi))
            buf[at:at + size] = v.to_bytes(size, order)


def _unpack(items, little, data, offset):
    order = "little" if little else "big"
    out = []
    for c, kind, off, size, is_str in items:
        at = offset + off
        chunk = bytes(data[at:at + size])
        if kind == "s":
            out.append(chunk)
        elif kind == "p":
            m = min(chunk[0], size - 1) if size > 0 else 0
            out.append(chunk[1:1 + m])
        elif kind == "c":
            out.append(chunk)
        elif kind == "?":
            out.append(chunk != b"\x00")
        elif kind == "f":
            out.append(_native.bits_float(int.from_bytes(chunk, order), size))
        else:
            out.append(int.from_bytes(chunk, order, signed=(kind == "i")))
    return tuple(out)


class Struct:
    def __init__(self, format):
        self._items, self.size, self._little = _parse(format)
        self.format = format.decode("latin-1") if isinstance(format, (bytes, bytearray)) else format

    def pack(self, *values):
        if len(values) != len(self._items):
            raise error("pack expected %d items for packing (got %d)" % (len(self._items), len(values)))
        buf = bytearray(self.size)
        _pack_into(self._items, self._little, buf, 0, values)
        return bytes(buf)

    def pack_into(self, buffer, offset, *values):
        if len(values) != len(self._items):
            raise error("pack_into expected %d items for packing (got %d)" % (len(self._items), len(values)))
        if offset < 0:
            if offset + len(buffer) < 0:
                raise error("offset %d out of range for %d-byte buffer" % (offset, len(buffer)))
            offset += len(buffer)
        if len(buffer) - offset < self.size:
            if offset > len(buffer):
                raise error("offset %d out of range for %d-byte buffer" % (offset, len(buffer)))
            raise error("pack_into requires a buffer of at least %d bytes for packing %d bytes at offset %d (actual buffer size is %d)" % (self.size + offset, self.size, offset, len(buffer)))
        _pack_into(self._items, self._little, buffer, offset, values)

    def unpack(self, buffer):
        if len(buffer) != self.size:
            raise error("unpack requires a buffer of %d bytes" % self.size)
        return _unpack(self._items, self._little, buffer, 0)

    def unpack_from(self, buffer, offset=0):
        if offset < 0:
            if offset + len(buffer) < 0:
                raise error("offset %d out of range for %d-byte buffer" % (offset, len(buffer)))
            offset += len(buffer)
        if len(buffer) - offset < self.size:
            if offset > len(buffer):
                raise error("offset %d out of range for %d-byte buffer" % (offset, len(buffer)))
            raise error("unpack_from requires a buffer of at least %d bytes for unpacking %d bytes at offset %d (actual buffer size is %d)" % (self.size + offset, self.size, offset, len(buffer)))
        return _unpack(self._items, self._little, buffer, offset)

    def iter_unpack(self, buffer):
        if self.size == 0:
            raise error("cannot iteratively unpack with a struct of length 0")
        if len(buffer) % self.size:
            raise error("iterative unpacking requires a buffer of a multiple of %d bytes" % self.size)
        return (self.unpack_from(buffer, k) for k in range(0, len(buffer), self.size))


def pack(fmt, *values):
    return Struct(fmt).pack(*values)


def pack_into(fmt, buffer, offset, *values):
    return Struct(fmt).pack_into(buffer, offset, *values)


def unpack(fmt, buffer):
    return Struct(fmt).unpack(buffer)


def unpack_from(fmt, buffer, offset=0):
    return Struct(fmt).unpack_from(buffer, offset)


def iter_unpack(fmt, buffer):
    return Struct(fmt).iter_unpack(buffer)
