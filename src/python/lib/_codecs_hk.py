"""The Hong Kong codec of CPython's `_codecs_hk`: Big5-HKSCS, which extends Big5.

The codec consults the tables of `cjk.bin` in the order of CPython's C codec, so outputs
and error spans match. Four codes stand for a letter and a combining mark, and the encoder
writes them for those pairs.
"""
import _codecs_tw
import _multibytecodec as _mbc

_toofew = _mbc.toofew
_t = {}
_pairs = {0x8862: "\xca\u0304", 0x8864: "\xca\u030c", 0x88A3: "\xea\u0304",
          0x88A5: "\xea\u030c"}


def _hk():
    found = _t.get("hk")
    if found is None:
        dec, diff = _mbc.table(7)
        found = _t["hk"] = (dec, _mbc.patch(_mbc.inverse(dec), diff))
    return found


def _encode(st, s, i, n, out, flags):
    b5 = _codecs_tw.big5()[1]
    enc = _hk()[1]
    while i < n:
        c = ord(s[i])
        if c < 0x80:
            out.append(c)
            i += 1
            continue
        size = 1
        if c == 0xCA or c == 0xEA:
            c2 = ord(s[i + 1]) if n - i >= 2 else 0
            if n - i >= 2 and c2 < 0x10000 and c2 & 0xFFF7 == 0x0304:
                code = (0x8862, 0x8864, 0x88A3, 0x88A5)[((c >> 4) | (c2 >> 3)) & 3]
                size = 2
            elif n - i < 2 and not flags & _mbc.flush:
                return _toofew, i
            else:
                code = 0x8866 if c == 0xCA else 0x88A7
        elif c < 0x10000 or 0x20000 <= c < 0x30000:
            code = enc.get(c)
            if code is None and c < 0x10000:
                code = b5.get(c)
            if code is None:
                return 1, i
        else:
            return 1, i
        out += bytes((code >> 8, code & 0xFF))
        i += size
    return 0, i


def _decode(st, d, i, n, out):
    b5 = _codecs_tw.big5()[0]
    dec = _hk()[0]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        c2 = d[i + 1]
        code = c << 8 | c2
        u = None
        if not 0xC6 <= c <= 0xC8 or (c < 0xC7 and c2 < 0xA1):
            u = b5.get(code)
        if u is None:
            u = dec.get(code)
        if u is not None:
            out.append(chr(u))
        elif code in _pairs:
            out.append(_pairs[code])
        else:
            return 1, i
        i += 2
    return 0, i


def getcodec(encoding):
    if not isinstance(encoding, str):
        raise TypeError("encoding name must be a string.")
    if encoding != "big5hkscs":
        raise LookupError("no such codec is supported.")
    return _mbc.__create_codec(_mbc._Codec(encoding, _encode, _decode))
