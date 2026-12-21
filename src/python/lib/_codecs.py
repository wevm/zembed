"""The codec registry, the error handlers and the codecs of CPython's `_codecs`.

The native codecs run in `nat_codecs.zig`. Each stops at an error its handler does not
settle there, and this module builds the exception, calls the handler and resumes.
"""
import _native

_search = []
_cache = {}
_BUILTIN_ERRORS = ("strict", "ignore", "replace", "xmlcharrefreplace", "backslashreplace",
                   "namereplace", "surrogateescape", "surrogatepass")

_UTF8, _ASCII, _LATIN1, _U16LE, _U16BE, _U32LE, _U32BE, _UTF7, _UESC, _RAWESC = range(10)


def register(search_function):
    if not callable(search_function):
        raise TypeError("argument must be callable")
    _search.append(search_function)
    # CPython caches UTF-8 from the first search function at startup, so it resolves later
    # even when imports cannot.
    if len(_search) == 1 and "utf-8" not in _cache:
        r = search_function("utf-8")
        if isinstance(r, tuple) and len(r) == 4:
            _cache["utf-8"] = r


def unregister(search_function):
    for i in range(len(_search)):
        if _search[i] == search_function:
            del _search[i]
            _cache.clear()
            return


def _norm(encoding):
    out = []
    for c in encoding:
        if c == " ":
            out.append("-")
        elif "A" <= c <= "Z":
            out.append(chr(ord(c) + 32))
        else:
            out.append(c)
    return "".join(out)


def _check_name(encoding, fname):
    if not isinstance(encoding, str):
        raise TypeError("%s() argument must be str, not %s" % (fname, type(encoding).__name__))
    if "\0" in encoding:
        raise ValueError("embedded null character")


def lookup(encoding):
    _check_name(encoding, "lookup")
    key = _norm(encoding)
    r = _cache.get(key)
    if r is not None:
        return r
    if not _search:
        try:
            import encodings
        except ImportError:
            pass
        if not _search:
            raise LookupError("no codec search functions registered: can't find encoding")
    for f in list(_search):
        r = f(key)
        if r is None:
            continue
        if not isinstance(r, tuple) or len(r) != 4:
            raise TypeError("codec search functions must return 4-tuples")
        _cache[key] = r
        return r
    raise LookupError("unknown encoding: %s" % encoding)


def _forget_codec(encoding):
    _cache.pop(_norm(encoding), None)


def _normalize_encoding(encoding):
    if not isinstance(encoding, str):
        raise TypeError("_normalize_encoding() argument 'encoding' must be str, not %s" % type(encoding).__name__)
    return _native.normalize_encoding(encoding)


def _errors_arg(errors, fname, n):
    if errors is None:
        return "strict"
    if not isinstance(errors, str):
        raise TypeError("%s() argument %d must be str or None, not %s" % (fname, n, type(errors).__name__))
    if "\0" in errors:
        raise ValueError("embedded null character")
    return errors


def _apply(fname, which, obj, encoding, errors):
    _check_name(encoding, fname)
    if not isinstance(errors, str):
        raise TypeError("%s() argument 'errors' must be str, not %s" % (fname, type(errors).__name__))
    codec = lookup(encoding)
    r = _noted(codec[which], obj, errors, which, encoding)
    if not isinstance(r, tuple) or len(r) != 2:
        raise TypeError("%s must return a tuple (object, integer)" % ("encoder" if which == 0 else "decoder"))
    return r[0]


def _noted(f, obj, errors, which, encoding):
    """Calls a codec and notes its name on what it raises, as CPython does."""
    try:
        return f(obj, errors)
    except Exception as e:
        e.add_note("%s with %r codec failed" % ("encoding" if which == 0 else "decoding", encoding))
        raise


def encode(obj, encoding="utf-8", errors="strict"):
    return _apply("encode", 0, obj, encoding, errors)


def decode(obj, encoding="utf-8", errors="strict"):
    return _apply("decode", 1, obj, encoding, errors)


# Error handlers.

_handlers = {}


def register_error(errors, handler, /):
    if not isinstance(errors, str):
        raise TypeError("register_error() argument 1 must be str, not %s" % type(errors).__name__)
    if not callable(handler):
        raise TypeError("handler must be callable")
    _handlers[errors] = handler


def lookup_error(name, /):
    if not isinstance(name, str):
        raise TypeError("lookup_error() argument must be str, not %s" % type(name).__name__)
    h = _handlers.get(name)
    if h is None:
        raise LookupError("unknown error handler name '%s'" % name)
    return h


def _unregister_error(errors, /):
    if errors in _BUILTIN_ERRORS:
        raise ValueError("cannot un-register built-in error handler '%s'" % errors)
    return _handlers.pop(errors, None) is not None


def _wrong(exc):
    return TypeError("don't know how to handle %s in error callback" % type(exc).__name__)


def _strict_errors(exc, /):
    if issubclass(type(exc), BaseException):
        raise exc
    raise TypeError("codec must pass exception instance")


def _span(exc):
    """The object, start and end of a Unicode error, checked and clamped as CPython does."""
    o = exc.object
    if isinstance(exc, UnicodeDecodeError):
        if not isinstance(o, (bytes, bytearray)):
            raise TypeError("object attribute must be bytes")
    elif not isinstance(o, str):
        raise TypeError("object attribute must be unicode")
    n = len(o)
    start = exc.start
    start = 0 if start < 0 else start
    if start >= n:
        start = 0 if n == 0 else n - 1
    end = exc.end
    end = 1 if end < 1 else end
    end = n if end > n else end
    return o, start, end


def _kind(exc, *kinds):
    # The real type decides, as CPython's C handlers check it, so a `__class__` that claims a
    # Unicode error does not pass.
    for k in kinds:
        if issubclass(type(exc), k):
            return k
    raise _wrong(exc)


def _ignore_errors(exc, /):
    _kind(exc, UnicodeEncodeError, UnicodeDecodeError, UnicodeTranslateError)
    return ("", _span(exc)[2])


def _replace_errors(exc, /):
    k = _kind(exc, UnicodeEncodeError, UnicodeDecodeError, UnicodeTranslateError)
    o, start, end = _span(exc)
    if k is UnicodeDecodeError:
        return ("\ufffd", end)
    return (("?" if k is UnicodeEncodeError else "\ufffd") * max(end - start, 0), end)


def _hex_escape(o):
    if o < 0x100:
        return "\\x%02x" % o
    if o < 0x10000:
        return "\\u%04x" % o
    return "\\U%08x" % o


def _backslashreplace_errors(exc, /):
    k = _kind(exc, UnicodeEncodeError, UnicodeDecodeError, UnicodeTranslateError)
    o, start, end = _span(exc)
    if k is UnicodeDecodeError:
        return ("".join("\\x%02x" % b for b in o[start:end]), end)
    return ("".join(_hex_escape(ord(c)) for c in o[start:end]), end)


def _xmlcharrefreplace_errors(exc, /):
    _kind(exc, UnicodeEncodeError)
    o, start, end = _span(exc)
    return ("".join("&#%d;" % ord(c) for c in o[start:end]), end)


def _namereplace_errors(exc, /):
    _kind(exc, UnicodeEncodeError)
    o, start, end = _span(exc)
    import unicodedata
    out = []
    for c in o[start:end]:
        n = unicodedata.name(c, None)
        out.append(_hex_escape(ord(c)) if n is None else "\\N{%s}" % n)
    return ("".join(out), end)


def _surrogateescape(exc, /):
    k = _kind(exc, UnicodeDecodeError, UnicodeEncodeError)
    o, start, end = _span(exc)
    if k is UnicodeDecodeError:
        out = []
        i = start
        while i < end and len(out) < 4 and o[i] >= 0x80:
            out.append(chr(0xDC00 + o[i]))
            i += 1
        if not out:
            raise exc
        return ("".join(out), i)
    out = bytearray()
    for c in o[start:end]:
        v = ord(c)
        if not 0xDC80 <= v <= 0xDCFF:
            raise exc
        out.append(v - 0xDC00)
    return (bytes(out), end)


def _standard(encoding):
    """The UTF codec an encoding name selects: (unit bytes, big-endian), or None."""
    n = encoding.lower().replace("_", "-")
    if not n.startswith("utf"):
        return None
    n = n[3:]
    if n.startswith("-"):
        n = n[1:]
    if n in ("8", "8-variant"):
        return (1, False)
    for size in ("16", "32"):
        if n.startswith(size):
            rest = n[2:]
            if rest in ("-le", "-be"):
                rest = rest[1:]
            if rest == "":
                return (int(size) // 8, False)
            if rest in ("le", "be"):
                return (int(size) // 8, rest == "be")
    return None


def _surrogatepass(exc, /):
    _kind(exc, UnicodeEncodeError, UnicodeDecodeError)
    _span(exc)
    if isinstance(exc, UnicodeEncodeError):
        std = _standard(exc.encoding)
        if std is None:
            raise exc
        size, big = std
        out = bytearray()
        for c in exc.object[exc.start:exc.end]:
            o = ord(c)
            if not 0xD800 <= o <= 0xDFFF:
                raise exc
            if size == 1:
                out += bytes([0xE0 | (o >> 12), 0x80 | ((o >> 6) & 0x3F), 0x80 | (o & 0x3F)])
            else:
                out += o.to_bytes(size, "big" if big else "little")
        return (bytes(out), exc.end)
    if isinstance(exc, UnicodeDecodeError):
        std = _standard(exc.encoding)
        if std is None:
            raise exc
        size, big = std
        data = exc.object
        s = exc.start
        o = 0
        n = 3 if size == 1 else size
        if len(data) - s >= n:
            if size == 1:
                b = data[s:s + 3]
                if b[0] & 0xF0 == 0xE0 and b[1] & 0xC0 == 0x80 and b[2] & 0xC0 == 0x80:
                    o = ((b[0] & 0x0F) << 12) | ((b[1] & 0x3F) << 6) | (b[2] & 0x3F)
            else:
                o = int.from_bytes(data[s:s + size], "big" if big else "little")
        if not 0xD800 <= o <= 0xDFFF:
            raise exc
        return (chr(o), s + n)
    raise _wrong(exc)


for _n, _f in (("strict", _strict_errors), ("ignore", _ignore_errors), ("replace", _replace_errors),
               ("xmlcharrefreplace", _xmlcharrefreplace_errors),
               ("backslashreplace", _backslashreplace_errors), ("namereplace", _namereplace_errors),
               ("surrogateescape", _surrogateescape), ("surrogatepass", _surrogatepass)):
    _handlers[_n] = _f
    _f.__name__ = _f.__qualname__ = _f.__name__[1:]


def _call_handler(errors, exc, length, decoding):
    r = lookup_error(errors)(exc)
    kind = "decoding" if decoding else "encoding"
    if not isinstance(r, tuple) or len(r) != 2 or not isinstance(r[1], int) or \
            not (isinstance(r[0], str) or (not decoding and isinstance(r[0], bytes))):
        if decoding:
            raise TypeError("decoding error handler must return (str, int) tuple")
        raise TypeError("encoding error handler must return (str/bytes, int) tuple")
    rep, pos = r
    if decoding:
        length = len(exc.object)
    if pos < 0:
        pos += length
    if not 0 <= pos <= length:
        raise IndexError("position %d from error handler out of bounds" % r[1])
    return rep, pos


# Running the native codecs.

def _data(data, fname, accept_str=False):
    if isinstance(data, (bytes, bytearray)):
        return data
    if isinstance(data, str):
        if accept_str:
            return data.encode("utf-8")
        raise TypeError("a bytes-like object is required, not 'str'")
    try:
        return bytes(memoryview(data))
    except TypeError:
        raise TypeError("a bytes-like object is required, not '%s'" % type(data).__name__) from None


def _str(s, fname):
    if not isinstance(s, str):
        raise TypeError("%s() argument 1 must be str, not %s" % (fname, type(s).__name__))
    return s


def _final(final):
    if isinstance(final, float):
        raise TypeError("'float' object cannot be interpreted as an integer")
    return bool(int(final))


def _warn_escape(c):
    if c > 0xFF:
        msg = '"\\%o" is an invalid octal escape sequence. ' % c
    else:
        msg = '"\\%c" is an invalid escape sequence. ' % c
    try:
        import warnings
    except ImportError:
        return
    warnings.warn(msg + "Such sequences will not work in the future. ", DeprecationWarning, stacklevel=3)


def _decode(kind, name, data, errors, final, pos=0):
    """Runs a native decoder: (text, consumed)."""
    parts = []
    warn = -1
    length = len(data)
    while True:
        s, pos, stop, w = _native.codec_decode(kind, data, errors, final, pos)
        parts.append(s)
        if warn < 0:
            warn = w
        if stop is None:
            break
        exc = UnicodeDecodeError(name, bytes(data), stop[0], stop[1], stop[2])
        rep, pos = _call_handler(errors, exc, len(data), True)
        data = exc.object
        if not isinstance(data, bytes):
            raise TypeError("exception attribute object must be bytes")
        parts.append(rep)
    if warn >= 0:
        _warn_escape(warn)
    return "".join(parts), (length if final else pos)


def _encode(kind, name, s, errors):
    """Runs a native encoder: the bytes."""
    parts = []
    pos = 0
    while True:
        b, pos, stop = _native.codec_encode(kind, s, errors, pos)
        parts.append(b)
        if stop is None:
            return b"".join(parts)
        exc = UnicodeEncodeError(name, s, stop[0], stop[1], stop[2])
        rep, pos = _call_handler(errors, exc, len(s), False)
        parts.append(_encode_rep(kind, name, s, rep, stop))


def _encode_rep(kind, name, s, rep, stop):
    """Encodes a handler's replacement, which a UTF codec takes only as ASCII."""
    if isinstance(rep, bytes):
        unit = (1, 1, 1, 2, 2, 4, 4)[kind] if kind < 7 else 1
        if len(rep) % unit:
            raise UnicodeEncodeError(name, s, stop[0], stop[1], stop[2])
        return rep
    if kind not in (_ASCII, _LATIN1) and not rep.isascii():
        raise UnicodeEncodeError(name, s, stop[0], stop[1], stop[2])
    b, _, bad = _native.codec_encode(kind, rep, "strict", 0)
    if bad is not None:
        raise UnicodeEncodeError(name, s, stop[0], stop[1], stop[2])
    return b


def utf_8_decode(data, errors=None, final=False, /):
    return _decode(_UTF8, "utf-8", _data(data, "utf_8_decode"), _errors_arg(errors, "utf_8_decode", 2), _final(final))


def utf_8_encode(text, errors=None, /):
    s = _str(text, "utf_8_encode")
    return _encode(_UTF8, "utf-8", s, _errors_arg(errors, "utf_8_encode", 2)), len(s)


def ascii_decode(data, errors=None, /):
    return _decode(_ASCII, "ascii", _data(data, "ascii_decode"), _errors_arg(errors, "ascii_decode", 2), True)


def ascii_encode(text, errors=None, /):
    s = _str(text, "ascii_encode")
    return _encode(_ASCII, "ascii", s, _errors_arg(errors, "ascii_encode", 2)), len(s)


def latin_1_decode(data, errors=None, /):
    return _decode(_LATIN1, "latin-1", _data(data, "latin_1_decode"), _errors_arg(errors, "latin_1_decode", 2), True)


def latin_1_encode(text, errors=None, /):
    s = _str(text, "latin_1_encode")
    return _encode(_LATIN1, "latin-1", s, _errors_arg(errors, "latin_1_encode", 2)), len(s)


def utf_7_decode(data, errors=None, final=False, /):
    return _decode(_UTF7, "utf7", _data(data, "utf_7_decode"), _errors_arg(errors, "utf_7_decode", 2), _final(final))


def utf_7_encode(text, errors=None, /):
    s = _str(text, "utf_7_encode")
    return _encode(_UTF7, "utf7", s, _errors_arg(errors, "utf_7_encode", 2)), len(s)


def _wide_encode(fname, size, s, errors, byteorder):
    s = _str(s, fname)
    errors = _errors_arg(errors, fname, 2)
    little = (_U16LE, _U32LE)[size == 4]
    big = (_U16BE, _U32BE)[size == 4]
    base = "utf-%d" % (size * 8)
    if byteorder == 0:
        bom = b"\xff\xfe" if size == 2 else b"\xff\xfe\x00\x00"
        return bom + _encode(little, base, s, errors), len(s)
    if byteorder < 0:
        return _encode(little, base + "-le", s, errors), len(s)
    return _encode(big, base + "-be", s, errors), len(s)


def _wide_decode(fname, size, data, errors, byteorder, final):
    data = _data(data, fname)
    errors = _errors_arg(errors, fname, 2)
    final = _final(final)
    pos = 0
    if byteorder == 0 and len(data) >= size:
        head = data[:size]
        if head == (b"\xff\xfe" if size == 2 else b"\xff\xfe\x00\x00"):
            byteorder, pos = -1, size
        elif head == (b"\xfe\xff" if size == 2 else b"\x00\x00\xfe\xff"):
            byteorder, pos = 1, size
    elif byteorder == 0 and not final:
        return "", 0, 0
    big = byteorder > 0
    kind = (_U16BE if big else _U16LE) if size == 2 else (_U32BE if big else _U32LE)
    name = "utf-%d-%s" % (size * 8, "be" if big else "le")
    s, n = _decode(kind, name, data, errors, final, pos)
    return s, n, byteorder


def utf_16_encode(text, errors=None, byteorder=0, /):
    return _wide_encode("utf_16_encode", 2, text, errors, byteorder)


def utf_16_le_encode(text, errors=None, /):
    return _wide_encode("utf_16_le_encode", 2, text, errors, -1)


def utf_16_be_encode(text, errors=None, /):
    return _wide_encode("utf_16_be_encode", 2, text, errors, 1)


def utf_16_decode(data, errors=None, final=False, /):
    s, n, _ = _wide_decode("utf_16_decode", 2, data, errors, 0, final)
    return s, n


def utf_16_le_decode(data, errors=None, final=False, /):
    s, n, _ = _wide_decode("utf_16_le_decode", 2, data, errors, -1, final)
    return s, n


def utf_16_be_decode(data, errors=None, final=False, /):
    s, n, _ = _wide_decode("utf_16_be_decode", 2, data, errors, 1, final)
    return s, n


def utf_16_ex_decode(data, errors=None, byteorder=0, final=False, /):
    return _wide_decode("utf_16_ex_decode", 2, data, errors, byteorder, final)


def utf_32_encode(text, errors=None, byteorder=0, /):
    return _wide_encode("utf_32_encode", 4, text, errors, byteorder)


def utf_32_le_encode(text, errors=None, /):
    return _wide_encode("utf_32_le_encode", 4, text, errors, -1)


def utf_32_be_encode(text, errors=None, /):
    return _wide_encode("utf_32_be_encode", 4, text, errors, 1)


def utf_32_decode(data, errors=None, final=False, /):
    s, n, _ = _wide_decode("utf_32_decode", 4, data, errors, 0, final)
    return s, n


def utf_32_le_decode(data, errors=None, final=False, /):
    s, n, _ = _wide_decode("utf_32_le_decode", 4, data, errors, -1, final)
    return s, n


def utf_32_be_decode(data, errors=None, final=False, /):
    s, n, _ = _wide_decode("utf_32_be_decode", 4, data, errors, 1, final)
    return s, n


def utf_32_ex_decode(data, errors=None, byteorder=0, final=False, /):
    return _wide_decode("utf_32_ex_decode", 4, data, errors, byteorder, final)


def unicode_escape_decode(data, errors=None, final=True, /):
    data = _data(data, "unicode_escape_decode", True)
    return _decode(_UESC, "unicodeescape", data, _errors_arg(errors, "unicode_escape_decode", 2), _final(final))


def unicode_escape_encode(text, errors=None, /):
    s = _str(text, "unicode_escape_encode")
    _errors_arg(errors, "unicode_escape_encode", 2)
    return _native.codec_encode(_UESC, s, "strict", 0)[0], len(s)


def raw_unicode_escape_decode(data, errors=None, final=True, /):
    data = _data(data, "raw_unicode_escape_decode", True)
    return _decode(_RAWESC, "rawunicodeescape", data, _errors_arg(errors, "raw_unicode_escape_decode", 2),
                   _final(final))


def raw_unicode_escape_encode(text, errors=None, /):
    s = _str(text, "raw_unicode_escape_encode")
    _errors_arg(errors, "raw_unicode_escape_encode", 2)
    return _native.codec_encode(_RAWESC, s, "strict", 0)[0], len(s)


def escape_decode(data, errors=None, /):
    data = _data(data, "escape_decode", True)
    r, warn = _native.escape_decode(data, _errors_arg(errors, "escape_decode", 2))
    if warn >= 0:
        _warn_escape(warn)
    return r, len(data)


def escape_encode(data, errors=None, /):
    if not isinstance(data, bytes):
        raise TypeError("escape_encode() argument 1 must be bytes, not %s" % type(data).__name__)
    _errors_arg(errors, "escape_encode", 2)
    return _native.escape_encode(data), len(data)


def readbuffer_encode(data, errors=None, /):
    data = bytes(_data(data, "readbuffer_encode", True))
    _errors_arg(errors, "readbuffer_encode", 2)
    return data, len(data)


# Charmap codecs.

class _EncodingMap:
    """The reverse of a 256-character decoding table, from `charmap_build`."""

    def __init__(self, table, size):
        self._table = table
        self._size = size

    def size(self):
        return self._size


_EncodingMap.__module__ = "builtins"
_EncodingMap.__name__ = _EncodingMap.__qualname__ = "EncodingMap"


def charmap_build(map, /):
    if not isinstance(map, str):
        raise TypeError("charmap_build() argument must be str, not %s" % type(map).__name__)
    t = _native.charmap_build(map)
    if t is None:
        return {ord(map[i]): i for i in range(len(map))}
    pages, blocks = set(), set()
    for i in range(1, 256):
        o = ord(map[i])
        if o != 0xFFFE:
            pages.add(o >> 11)
            blocks.add(o >> 7)
    if len(pages) >= 0xFF or len(blocks) >= 0xFF:
        return {ord(map[i]): i for i in range(len(map))}
    return _EncodingMap(t, 56 + 16 * len(pages) + 128 * len(blocks))


def charmap_decode(data, errors=None, mapping=None, /):
    data = _data(data, "charmap_decode")
    errors = _errors_arg(errors, "charmap_decode", 2)
    if mapping is None:
        return _decode(_LATIN1, "latin-1", data, errors, True)
    fast = isinstance(mapping, str) or type(mapping) is dict
    parts = []
    pos = 0
    while True:
        if fast:
            s, pos, stop = _native.charmap_decode(data, mapping, pos)
        else:
            s, pos, stop = _charmap_decode_slow(data, mapping, pos)
        parts.append(s)
        if stop is None:
            return "".join(parts), len(data)
        exc = UnicodeDecodeError("charmap", bytes(data), stop[0], stop[1], stop[2])
        rep, pos = _call_handler(errors, exc, len(data), True)
        data = exc.object
        parts.append(rep)


def _charmap_decode_slow(data, mapping, pos):
    out = []
    n = len(data)
    while pos < n:
        try:
            v = mapping[data[pos]]
        except LookupError:
            v = None
        if v is None:
            return "".join(out), pos, (pos, pos + 1, "character maps to <undefined>")
        if isinstance(v, int):
            if not 0 <= v < 0x110000:
                raise TypeError("character mapping must be in range(0x110000)")
            if v == 0xFFFE:
                return "".join(out), pos, (pos, pos + 1, "character maps to <undefined>")
            v = chr(v)
        elif not isinstance(v, str):
            raise TypeError("character mapping must return integer, None or str")
        elif v == "\ufffe":
            return "".join(out), pos, (pos, pos + 1, "character maps to <undefined>")
        out.append(v)
        pos += 1
    return "".join(out), pos, None


def _charmap_one(c, mapping):
    """The bytes `mapping` gives a character, or None."""
    if isinstance(mapping, _EncodingMap) or type(mapping) is dict:
        b, _, stop = _native.charmap_encode(c, mapping._table if isinstance(mapping, _EncodingMap) else mapping, 0)
        return None if stop is not None else b
    try:
        v = mapping[ord(c)]
    except LookupError:
        return None
    if v is None:
        return None
    if isinstance(v, int):
        if not 0 <= v < 256:
            raise TypeError("character mapping must be in range(256)")
        return bytes([v])
    if isinstance(v, bytes):
        return v
    raise TypeError("character mapping must return integer, bytes or None, not %s" % type(v).__name__)


def charmap_encode(text, errors=None, mapping=None, /):
    s = _str(text, "charmap_encode")
    errors = _errors_arg(errors, "charmap_encode", 2)
    if mapping is None:
        return _encode(_LATIN1, "latin-1", s, errors), len(s)
    table = mapping._table if isinstance(mapping, _EncodingMap) else mapping
    fast = isinstance(mapping, _EncodingMap) or type(mapping) is dict
    parts = []
    pos = 0
    n = len(s)
    while True:
        if fast:
            b, pos, stop = _native.charmap_encode(s, table, pos)
        else:
            out = []
            stop = None
            while pos < n:
                r = _charmap_one(s[pos], mapping)
                if r is None:
                    end = pos + 1
                    while end < n and _charmap_one(s[end], mapping) is None:
                        end += 1
                    stop = (pos, end, "character maps to <undefined>")
                    break
                out.append(r)
                pos += 1
            b = b"".join(out)
        parts.append(b)
        if stop is None:
            return b"".join(parts), n
        exc = UnicodeEncodeError("charmap", s, stop[0], stop[1], stop[2])
        rep, pos = _call_handler(errors, exc, n, False)
        if isinstance(rep, str):
            for c in rep:
                r = _charmap_one(c, mapping)
                if r is None:
                    raise UnicodeEncodeError("charmap", s, stop[0], stop[1], stop[2])
                parts.append(r)
        else:
            parts.append(rep)


# The paths of `str.encode`, `bytes.decode`, `str()` and `bytes()`.

_BUILTIN = {"utf8": (_UTF8, "utf-8"), "u8": (_UTF8, "utf-8"), "utf": (_UTF8, "utf-8"),
            "cp65001": (_UTF8, "utf-8"), "ascii": (_ASCII, "ascii"), "usascii": (_ASCII, "ascii"),
            "646": (_ASCII, "ascii"), "latin1": (_LATIN1, "latin-1"), "latin": (_LATIN1, "latin-1"),
            "iso88591": (_LATIN1, "latin-1"), "l1": (_LATIN1, "latin-1"), "8859": (_LATIN1, "latin-1"),
            "cp819": (_LATIN1, "latin-1"), "utf16": (2, 0), "utf16le": (2, -1), "utf16be": (2, 1),
            "utf32": (4, 0), "utf32le": (4, -1), "utf32be": (4, 1)}


def _builtin(encoding):
    k = encoding.lower().replace("-", "").replace("_", "").replace(" ", "")
    return _BUILTIN.get(k)


def _str_encode(s, encoding, errors):
    if errors is None:
        errors = "strict"
    b = _builtin(encoding)
    if b is not None:
        if isinstance(b[1], int):
            return _wide_encode("encode", b[0], s, errors, b[1])[0]
        return _encode(b[0], b[1], s, errors)
    codec = lookup(encoding)
    if getattr(codec, "_is_text_encoding", True) is False:
        raise LookupError("'%s' is not a text encoding; use codecs.encode() to handle arbitrary codecs" % encoding)
    r = _noted(codec[0], s, errors, 0, encoding)
    if not isinstance(r, tuple) or len(r) != 2:
        raise TypeError("encoder must return a tuple (object, integer)")
    r = r[0]
    if isinstance(r, bytearray):
        return bytes(r)
    if not isinstance(r, bytes):
        raise TypeError("'%s' encoder returned '%s' instead of 'bytes'; use codecs.encode() to encode to arbitrary types"
                        % (encoding, type(r).__name__))
    return r


def _bytes_decode(data, encoding, errors):
    if errors is None:
        errors = "strict"
    b = _builtin(encoding)
    if b is not None:
        if isinstance(b[1], int):
            return _wide_decode("decode", b[0], data, errors, b[1], True)[0]
        return _decode(b[0], b[1], data, errors, True)[0]
    codec = lookup(encoding)
    if getattr(codec, "_is_text_encoding", True) is False:
        raise LookupError("'%s' is not a text encoding; use codecs.decode() to handle arbitrary codecs" % encoding)
    r = _noted(codec[1], data, errors, 1, encoding)
    if not isinstance(r, tuple) or len(r) != 2:
        raise TypeError("decoder must return a tuple (object, integer)")
    r = r[0]
    if not isinstance(r, str):
        raise TypeError("'%s' decoder returned '%s' instead of 'str'; use codecs.decode() to decode to arbitrary types"
                        % (encoding, type(r).__name__))
    return r


class _Native:
    """A function that behaves as a built-in: it does not bind as a method, so `encodings`
    can store it as a class attribute, and copies and pickles as itself."""

    def __init__(self, f):
        self._f = f
        self.__name__ = self.__qualname__ = f.__name__
        self.__doc__ = f.__doc__

    def __call__(self, *args, **kwargs):
        return self._f(*args, **kwargs)

    def __reduce__(self):
        return self.__name__

    def __copy__(self):
        return self

    def __deepcopy__(self, memo):
        return self

    def __repr__(self):
        return "<built-in function %s>" % self.__name__


for _n in ("utf_8_decode", "utf_8_encode", "ascii_decode", "ascii_encode", "latin_1_decode", "latin_1_encode",
           "utf_7_decode", "utf_7_encode", "utf_16_encode", "utf_16_le_encode", "utf_16_be_encode",
           "utf_16_decode", "utf_16_le_decode", "utf_16_be_decode", "utf_16_ex_decode", "utf_32_encode",
           "utf_32_le_encode", "utf_32_be_encode", "utf_32_decode", "utf_32_le_decode", "utf_32_be_decode",
           "utf_32_ex_decode", "unicode_escape_decode", "unicode_escape_encode", "raw_unicode_escape_decode",
           "raw_unicode_escape_encode", "escape_decode", "escape_encode", "readbuffer_encode", "charmap_build",
           "charmap_decode", "charmap_encode", "encode", "decode", "lookup", "register", "unregister",
           "register_error", "lookup_error"):
    globals()[_n] = _Native(globals()[_n])
del _n
