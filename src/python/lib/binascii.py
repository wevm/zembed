"""Conversion between binary data and ASCII, as CPython's `binascii` module.

The conversions run natively in `nat_bin.zig`. This module checks and converts the
arguments as CPython's argument clinic does. Base32, base85 and Ascii85 are not provided.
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
    if tobytes is not None:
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


# Public functions stay unbound on a class, as a C module's builtins do.
def _keep_unbound():
    import _native
    ns = globals()
    for k, v in list(ns.items()):
        if not k.startswith("_") and type(v) is type(_keep_unbound) and v.__globals__ is ns:
            _native.unbound(v)


_keep_unbound()
del _keep_unbound
