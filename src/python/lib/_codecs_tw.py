"""The Taiwanese codecs of CPython's `_codecs_tw`: Big5 and CP950.

Each codec consults the tables of `cjk.bin` in the order of CPython's C codec, so outputs
and error spans match. CP950 tries its extension before Big5 both ways.
"""
import _multibytecodec as _mbc

_toofew = _mbc.toofew
_t = {}


def big5():
    """Big5 decoding and encoding, then CP950's extension decoding and encoding."""
    found = _t.get("big5")
    if found is None:
        dec, diff, ext, ext_diff = _mbc.table(6)
        found = _t["big5"] = (dec, _mbc.patch(_mbc.inverse(dec), diff), ext,
                              _mbc.patch(_mbc.inverse(ext), ext_diff))
    return found


def _big5_encode(st, s, i, n, out, flags, cp950=False):
    t = big5()
    while i < n:
        c = ord(s[i])
        if c < 0x80:
            out.append(c)
        else:
            code = t[3].get(c) if cp950 else None
            if code is None:
                code = t[1].get(c)
            if code is None:
                return 1, i
            out += bytes((code >> 8, code & 0xFF))
        i += 1
    return 0, i


def _cp950_encode(st, s, i, n, out, flags):
    return _big5_encode(st, s, i, n, out, flags, True)


def _big5_decode(st, d, i, n, out, cp950=False):
    t = big5()
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        code = c << 8 | d[i + 1]
        u = t[2].get(code) if cp950 else None
        if u is None:
            u = t[0].get(code)
            if u is None:
                return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


def _cp950_decode(st, d, i, n, out):
    return _big5_decode(st, d, i, n, out, True)


_codecs = {"big5": (_big5_encode, _big5_decode), "cp950": (_cp950_encode, _cp950_decode)}


def getcodec(encoding):
    if not isinstance(encoding, str):
        raise TypeError("encoding name must be a string.")
    found = _codecs.get(encoding)
    if found is None:
        raise LookupError("no such codec is supported.")
    return _mbc.__create_codec(_mbc._Codec(encoding, found[0], found[1]))
