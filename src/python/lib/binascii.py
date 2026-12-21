"""Conversion between binary data and ASCII, as CPython's `binascii` module.

Hex, base64, uuencode, quoted-printable and the checksums run natively in `nat_bin.zig`.
Base32, base85 and Ascii85 run here, as CPython 3.15's `Modules/binascii.c` computes them.
This module checks and converts the arguments as CPython's argument clinic does.
"""
import _native


class Error(ValueError):
    pass


class Incomplete(Exception):
    pass


Error.__module__ = "binascii"
Incomplete.__module__ = "binascii"

BASE64_ALPHABET = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
URLSAFE_BASE64_ALPHABET = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
BASE32_ALPHABET = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
BASE32HEX_ALPHABET = b"0123456789ABCDEFGHIJKLMNOPQRSTUV"
BASE85_ALPHABET = (b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                   b"abcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~")
ASCII85_ALPHABET = bytes(range(33, 118))
Z85_ALPHABET = (b"0123456789abcdefghijklmnopqrstuvwxyz"
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?&<>()[]{}@%$#")
UU_ALPHABET = bytes(range(32, 96))
CRYPT_ALPHABET = b"./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
BINHEX_ALPHABET = b"!\"#$%&'()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr"


def _buffer(data):
    """The bytes of a bytes-like argument, as a `Py_buffer` converter reads them."""
    if isinstance(data, (bytes, bytearray)):
        return data
    if isinstance(data, memoryview) and not data.c_contiguous:
        raise BufferError("memoryview: underlying buffer is not C-contiguous")
    tobytes = getattr(type(data), "tobytes", None)
    if tobytes is not None and not isinstance(data, str):
        return tobytes(data)
    raise TypeError("a bytes-like object is required, not '%s'" % type(data).__name__)


def _ascii(data):
    """The bytes of an argument that may also be an ASCII str."""
    if isinstance(data, str):
        if not data.isascii():
            raise ValueError("string argument should contain only ASCII characters")
        return data.encode("ascii")
    if isinstance(data, (bytes, bytearray)):
        return data
    tobytes = getattr(type(data), "tobytes", None)
    if tobytes is not None and not (isinstance(data, memoryview) and not data.c_contiguous):
        return tobytes(data)
    raise TypeError("argument should be bytes, buffer or ASCII string, not '%s'"
                    % type(data).__name__)


def _bool(v):
    return True if v else False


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


def _unsigned(v):
    """An `unsigned_int(bitwise=True)` argument: any int, reduced modulo 2**32."""
    if isinstance(v, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    return _index(v) & 0xFFFFFFFF


def a2b_uu(data, /):
    """Decode a line of uuencoded data."""
    return _native.bin_a2b_uu(Error, _ascii(data))


def b2a_uu(data, /, *, backtick=False):
    """Uuencode line of data."""
    return _native.bin_b2a_uu(Error, _buffer(data), _bool(backtick))


_unset = object()


def a2b_base64(data, /, *, strict_mode=_unset, padded=True, alphabet=BASE64_ALPHABET,
               ignorechars=_unset, canonical=False):
    """Decode a line of base64 data."""
    data = _ascii(data)
    if ignorechars is _unset:
        ignore = None
    else:
        ignore = _buffer(ignorechars)
    if strict_mode is _unset:
        strict_mode = ignore is not None
    if not isinstance(alphabet, bytes):
        raise TypeError("a2b_base64() argument 'alphabet' must be bytes, not %s"
                        % type(alphabet).__name__)
    return _native.bin_a2b_base64(Error, data, _bool(strict_mode), _bool(padded), alphabet,
                                  ignore, _bool(canonical))


def b2a_base64(data, /, *, padded=True, wrapcol=0, newline=True, alphabet=BASE64_ALPHABET):
    """Base64-code line of data."""
    data = _buffer(data)
    alphabet = _buffer(alphabet)
    wrapcol = _index(wrapcol)
    if wrapcol < 0:
        raise ValueError("Cannot convert negative int")
    if wrapcol >= 1 << 64:
        raise OverflowError("Python int too large for C size_t")
    wrapcol = min(wrapcol, 1 << 62)
    return _native.bin_b2a_base64(data, _bool(padded), wrapcol, _bool(newline), alphabet)


def a2b_hex(hexstr, /, *, ignorechars=b""):
    """Binary data of hexadecimal representation."""
    return _native.bin_a2b_hex(Error, _ascii(hexstr), _buffer(ignorechars))


def unhexlify(hexstr, /, *, ignorechars=b""):
    """Binary data of hexadecimal representation."""
    return _native.bin_a2b_hex(Error, _ascii(hexstr), _buffer(ignorechars))


def b2a_hex(data, sep=_unset, bytes_per_sep=1):
    """Hexadecimal representation of binary data."""
    data = bytes(_buffer(data))
    if sep is _unset:
        return data.hex().encode("ascii")
    if isinstance(sep, str):
        if len(sep) != 1:
            raise ValueError("sep must be length 1.")
        if ord(sep) > 255:
            raise ValueError("sep must be ASCII.")
        sep = bytes([ord(sep)])
    elif not isinstance(sep, (bytes, bytearray)):
        raise TypeError("object of type '%s' has no len()" % type(sep).__name__)
    if len(sep) != 1:
        raise ValueError("sep must be length 1.")
    return _hex_sep(data, sep, _index(bytes_per_sep))


def _hex_sep(data, sep, per):
    digits = data.hex().encode("ascii")
    if per == 0 or not data:
        return digits
    step = abs(per)
    n = len(data)
    if per > 0:
        first = n % step or step
        groups = [digits[:2 * first]]
        k = first
    else:
        groups = []
        k = 0
    while k < n:
        groups.append(digits[2 * k:2 * (k + step)])
        k += step
    return sep.join(g for g in groups if g)


hexlify = b2a_hex


def crc32(data, crc=0, /):
    """Compute CRC-32 incrementally."""
    return _native.bin_crc32(_buffer(data), _unsigned(crc))


def crc_hqx(data, crc, /):
    """Compute CRC-CCITT incrementally."""
    return _native.bin_crc_hqx(_buffer(data), _unsigned(crc))


def a2b_qp(data, header=False):
    """Decode a string of qp-encoded data."""
    return _native.bin_a2b_qp(_ascii(data), _bool(header))


def b2a_qp(data, quotetabs=False, istext=True, header=False):
    """Encode a string using quoted-printable encoding."""
    return _native.bin_b2a_qp(_buffer(data), _bool(quotetabs), _bool(istext), _bool(header))


def _size_t(v):
    """A `size_t` argument such as `wrapcol`, capped past any real output length."""
    v = _index(v)
    if v < 0:
        raise ValueError("Cannot convert negative int")
    if v >= 1 << 64:
        raise OverflowError("Python int too large for C size_t")
    return min(v, 1 << 62)


def _wrap(out, width):
    """`out` split into lines of `width` bytes, as `wraplines` inserts newlines."""
    if not width or len(out) <= width:
        return bytes(out)
    return b"\n".join([out[i:i + width] for i in range(0, len(out), width)])


_tables = {}


def _decoder(name, alphabet, size, pad):
    """The reverse table of a decode alphabet: 255 for a byte outside it, `size` for `pad`."""
    if not isinstance(alphabet, bytes):
        raise TypeError("%s() argument 'alphabet' must be bytes, not %s"
                        % (name, type(alphabet).__name__))
    if len(alphabet) != size:
        raise ValueError("alphabet must have length %d" % size)
    key = (alphabet, pad)
    table = _tables.get(key)
    if table is None:
        table = bytearray(b"\xff" * 256)
        for i, c in enumerate(alphabet):
            table[c] = i
        if pad >= 0:
            table[pad] = size
        table = _tables[key] = bytes(table)
    return table


def _encoder(alphabet, size):
    alphabet = _buffer(alphabet)
    if len(alphabet) != size:
        raise ValueError("alphabet must have length %d" % size)
    return alphabet


def _check_tail(leftchar, chunk, pow85):
    """Rejects a final group of `chunk` bytes whose digits another encoding would choose."""
    n_pad = 4 - chunk
    top = (leftchar >> (n_pad * 8)) << (n_pad * 8)
    if top // pow85[n_pad] != leftchar // pow85[n_pad]:
        raise Error("Non-zero padding bits")


_pow85 = (1, 85, 7225, 614125, 52200625)


def a2b_ascii85(data, /, *, foldspaces=False, adobe=False, ignorechars=b"", canonical=False):
    """Decode Ascii85 data."""
    data = _ascii(data)
    ignore = _buffer(ignorechars)
    foldspaces, canonical = _bool(foldspaces), _bool(canonical)
    start, end = 0, len(data)
    if _bool(adobe):
        if end < 2 or data[end - 2] != 0x7E or data[end - 1] != 0x3E:
            raise Error("Ascii85 encoded byte sequences must end with b'~>'")
        end -= 2
        if end >= 2 and data[0] == 0x3C and data[1] == 0x7E:
            start = 2
    out = bytearray()
    leftchar = group = 0
    from_z = False
    ch = 0
    i = start
    while i < end or group:
        if i < end:
            ch = data[i]
            digit = ch - 33 if 33 <= ch <= 117 else 255
        else:
            digit = 84
        if digit < 85:
            if group == 4 and leftchar * 85 + digit > 0xFFFFFFFF:
                raise Error("Ascii85 overflow")
            leftchar = leftchar * 85 + digit
            group += 1
        elif (ch == 0x79 and foldspaces) or ch == 0x7A:
            if group:
                raise Error("'%c' inside Ascii85 5-tuple" % ch)
            leftchar = 0x20202020 if ch == 0x79 else 0
            from_z = ch == 0x7A
            group = 5
        elif ch not in ignore:
            raise Error("Non-Ascii85 digit found: %c" % ch)
        if group == 5:
            left = end - i
            chunk = 3 + left if left < 1 else 4
            if chunk == 0:
                raise Error("Incomplete Ascii85 group")
            out += leftchar.to_bytes(4, "big")[:chunk]
            if canonical:
                if chunk == 4 and leftchar == 0 and not from_z:
                    raise Error("Non-canonical encoding, use 'z' for all-zero groups")
                if chunk < 4:
                    _check_tail(leftchar, chunk, _pow85)
            from_z = False
            leftchar = group = 0
        i += 1
    return bytes(out)


def _b2a85(data, table, pad, special):
    """The base85 digits of `data`. `special` maps a whole group's value to its short form."""
    out = bytearray()
    n = len(data)
    full = n - n % 4
    for i in range(0, full, 4):
        v = int.from_bytes(data[i:i + 4], "big")
        short = special.get(v)
        if short is not None:
            out.append(short)
            continue
        digits = bytearray(5)
        for k in range(4, -1, -1):
            digits[k] = table[v % 85]
            v //= 85
        out += digits
    rest = n - full
    if rest:
        v = int.from_bytes(bytes(data[full:]) + bytes(4 - rest), "big")
        if pad and v == 0 and 0 in special:
            out.append(special[0])
        else:
            digits = bytearray(5)
            for k in range(4, -1, -1):
                digits[k] = table[v % 85]
                v //= 85
            out += digits[:5 if pad else rest + 1]
    return out


def b2a_ascii85(data, /, *, foldspaces=False, wrapcol=0, pad=False, adobe=False):
    """Ascii85-encode data."""
    data = _buffer(data)
    wrapcol = _size_t(wrapcol)
    adobe = _bool(adobe)
    if adobe and wrapcol == 1:
        wrapcol = 2
    special = {0: 0x7A, 0x20202020: 0x79} if _bool(foldspaces) else {0: 0x7A}
    out = _b2a85(data, ASCII85_ALPHABET, _bool(pad), special)
    if adobe:
        out = b"<~" + out + b"~>"
    out = _wrap(out, wrapcol)
    if adobe and len(out) > 2 and out[-2] == 0x0A:
        out = out[:-3] + b"\n~>"
    return out


def a2b_base85(data, /, *, alphabet=BASE85_ALPHABET, ignorechars=b"", canonical=False):
    """Decode a line of Base85 data."""
    data = _ascii(data)
    table = _decoder("a2b_base85", alphabet, 85, -1)
    ignore = _buffer(ignorechars)
    canonical = _bool(canonical)
    out = bytearray()
    leftchar = group = 0
    end = len(data)
    i = 0
    while i < end or group:
        if i < end:
            ch = data[i]
            digit = table[ch]
        else:
            digit = 84
        if digit < 85:
            if group == 4 and leftchar * 85 + digit > 0xFFFFFFFF:
                raise Error("Base85 overflow in hunk starting at byte %d" % (i // 5 * 5))
            leftchar = leftchar * 85 + digit
            group += 1
        elif ch not in ignore:
            raise Error("bad Base85 character at position %d" % i)
        if group == 5:
            left = end - i
            chunk = 3 + left if left < 1 else 4
            if chunk == 0:
                raise Error("Incomplete Base85 group")
            out += leftchar.to_bytes(4, "big")[:chunk]
            if canonical and chunk < 4:
                _check_tail(leftchar, chunk, _pow85)
            leftchar = group = 0
        i += 1
    return bytes(out)


def b2a_base85(data, /, *, pad=False, wrapcol=0, alphabet=BASE85_ALPHABET):
    """Base85-code line of data."""
    data = _buffer(data)
    wrapcol = _size_t(wrapcol)
    table = _encoder(alphabet, 85)
    out = _b2a85(data, table, _bool(pad), {})
    if wrapcol and out:
        # Each line encodes a whole number of bytes.
        wrapcol = 5 if wrapcol < 5 else wrapcol // 5 * 5
    return _wrap(out, wrapcol)


def _base32_pad_error(octa, pads, ignore, at_start):
    """The error for a pad at `octa`, or None to skip it or to stop at a short group."""
    if octa in (2, 4, 5, 7) and octa + pads <= 8:
        return None
    if 0x3D in ignore:
        return None
    if octa in (1, 3, 6):
        return "stop"
    return "Leading padding not allowed" if octa == 0 and at_start else \
        "Excess padding not allowed"


def a2b_base32(data, /, *, padded=True, alphabet=BASE32_ALPHABET, ignorechars=b"",
               canonical=False):
    """Decode a line of base32 data."""
    data = _ascii(data)
    padded = _bool(padded)
    table = _decoder("a2b_base32", alphabet, 32, 0x3D)
    ignore = _buffer(ignorechars)
    canonical = _bool(canonical)
    out = bytearray()
    leftchar = octa = pads = 0
    for ch in data:
        if padded and ch == 0x3D:
            pads += 1
            why = _base32_pad_error(octa, pads, ignore, not out)
            if why is None:
                continue
            if why == "stop":
                break
            raise Error(why)
        v = table[ch]
        if v >= 32:
            if ch not in ignore:
                raise Error("Padding not allowed" if ch == 0x3D else
                            "Only base32 data is allowed")
            continue
        if pads and 0x3D not in ignore:
            raise Error("Excess data after padding" if octa + pads == 8 else
                        "Discontinuous padding not allowed")
        leftchar = (leftchar << 5) | v
        octa = (octa + 1) % 8
        bits = (octa * 5) % 8
        if octa in (2, 4, 5, 7, 0):
            out.append((leftchar >> bits) & 0xFF)
            leftchar &= (1 << bits) - 1
        if octa == 0:
            # A whole group starts the count of pads again, as the C loop's restart does.
            pads = 0
    if octa in (1, 3, 6):
        raise Error("Invalid base32-encoded string: number of data characters (%d) cannot be "
                    "1, 3, or 6 more than a multiple of 8" % (len(out) // 5 * 8 + octa))
    if padded and octa != 0 and octa + pads < 8:
        raise Error("Incorrect padding")
    if canonical and leftchar != 0:
        raise Error("Non-zero padding bits")
    return bytes(out)


def b2a_base32(data, /, *, padded=True, wrapcol=0, alphabet=BASE32_ALPHABET):
    """Base32-code line of data."""
    data = _buffer(data)
    padded = _bool(padded)
    wrapcol = _size_t(wrapcol)
    table = _encoder(alphabet, 32)
    out = bytearray()
    n = len(data)
    for i in range(0, n, 5):
        chunk = data[i:i + 5]
        v = int.from_bytes(bytes(chunk) + bytes(5 - len(chunk)), "big")
        count = (len(chunk) * 8 + 4) // 5
        for k in range(count):
            out.append(table[(v >> (35 - 5 * k)) & 0x1F])
        if count < 8 and padded:
            out += b"=" * (8 - count)
    if wrapcol and out:
        # Each line encodes a whole number of bytes.
        wrapcol = 8 if wrapcol < 8 else wrapcol // 8 * 8
    return _wrap(out, wrapcol)


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
