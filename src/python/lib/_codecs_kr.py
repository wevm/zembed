"""The Korean codecs of CPython's `_codecs_kr`: EUC-KR, CP949 and Johab.

Each codec consults the tables of `cjk.bin` in the order of CPython's C codec, so outputs
and error spans match. EUC-KR writes a CP949 syllable outside KS X 1001 as the eight-byte
make-up sequence of KS X 1001:1998 and reads that sequence back.
"""
import _multibytecodec as _mbc

_toofew = _mbc.toofew
_t = {}
_cho = bytes.fromhex("a1a2a4a7a8a9b1b2b3b5b6b7b8b9babbbcbdbe")
_jung = bytes.fromhex("bfc0c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3")
_jong = bytes.fromhex("d4a1a2a3a4a5a6a7a9aaabacadaeafb0b1b2b4b5b6b7b8babbbcbdbe")
_none = 0x7F
_fill = 0xFD
_bad = 0xFF
_cgk_cho = bytes.fromhex("0001" "7f02" "7f7f" "0304" "057f" "7f7f" "7f7f" "7f7f"
                         "0607" "087f" "090a" "0b0c" "0d0e" "0f10" "1112")
_cgk_jong = bytes.fromhex("0102" "0304" "0506" "077f" "0809" "0a0b" "0c0d" "0e0f"
                          "1011" "7f12" "1314" "1516" "7f17" "1819" "1a1b")
_jo_cho = bytes.fromhex("fffd000102030405060708090a0b0c0d0e0f101112ffffffffffffffffffffff")
_jo_jung = bytes.fromhex("fffffd0001020304ffff05060708090affff0b0c0d0e0f10ffff11121314ffff")
_jo_jong = bytes.fromhex("fffd0102030405060708090a0b0c0d0e0f10ff1112131415161718191a1bffff")
_jamo_cho = bytes.fromhex("fffd3132343738394142434546474849" "4a4b4c4d4effffffffffffffffffffff")
_jamo_jung = bytes.fromhex("fffffd4f50515253ffff545556575859" "ffff5a5b5c5d5e5fffff60616263ffff")
_jamo_jong = bytes.fromhex("fffd3132333435363739" "3a3b3c3d3e3f4041ff42"
                           "4445464748" "4a4b4c4d4effff")
_u2jo_cho = bytes.fromhex("02030405060708090a0b0c0d0e0f1011121314")
_u2jo_jung = bytes.fromhex("0304050607" "0a0b0c0d0e0f" "121314151617" "1a1b1c1d")
_u2jo_jong = bytes.fromhex("01020304050607" "08090a0b0c0d0e0f" "1011131415161718191a1b1c1d")
_u2jamo = (0x8841, 0x8C41, 0x8444, 0x9041, 0x8446, 0x8447, 0x9441, 0x9841, 0x9C41, 0x844A,
           0x844B, 0x844C, 0x844D, 0x844E, 0x844F, 0x8450, 0xA041, 0xA441, 0xA841, 0x8454,
           0xAC41, 0xB041, 0xB441, 0xB841, 0xBC41, 0xC041, 0xC441, 0xC841, 0xCC41, 0xD041,
           0x8461, 0x8481, 0x84A1, 0x84C1, 0x84E1, 0x8541, 0x8561, 0x8581, 0x85A1, 0x85C1,
           0x85E1, 0x8641, 0x8661, 0x8681, 0x86A1, 0x86C1, 0x86E1, 0x8741, 0x8761, 0x8781,
           0x87A1)


def kr():
    """KS X 1001 and CP949 extension decoding, and their encoding with 0x8000 on CP949."""
    found = _t.get("kr")
    if found is None:
        ksx1001, ext, diff = _mbc.table(5)
        enc = _mbc.patch(_mbc.inverse(ext, 0, _mbc.inverse(ksx1001)), diff)
        found = _t["kr"] = (ksx1001, ext, enc)
    return found


def _euc_kr_encode(st, s, i, n, out, flags, cp949=False):
    enc = kr()[2]
    while i < n:
        c = ord(s[i])
        i += 1
        if c < 0x80:
            out.append(c)
            continue
        code = enc.get(c) if c <= 0xFFFF else None
        if code is None:
            return 1, i - 1
        if cp949:
            out.append((code >> 8) | 0x80)
            out.append(code & 0xFF if code & 0x8000 else (code & 0xFF) | 0x80)
        elif code & 0x8000 == 0:
            out += bytes(((code >> 8) | 0x80, (code & 0xFF) | 0x80))
        else:
            c -= 0xAC00
            out += bytes((0xA4, 0xD4, 0xA4, _cho[c // 588], 0xA4, _jung[c // 28 % 21], 0xA4,
                          _jong[c % 28]))
    return 0, i


def _cp949_encode(st, s, i, n, out, flags):
    return _euc_kr_encode(st, s, i, n, out, flags, True)


def _makeup(d, i):
    """The syllable of the eight-byte make-up sequence at `i`, or None."""
    if d[i + 2] != 0xA4 or d[i + 4] != 0xA4 or d[i + 6] != 0xA4:
        return None
    c = d[i + 3]
    cho = _cgk_cho[c - 0xA1] if 0xA1 <= c <= 0xBE else _none
    c = d[i + 5]
    jung = c - 0xBF if 0xBF <= c <= 0xD3 else _none
    c = d[i + 7]
    jong = 0 if c == 0xD4 else _cgk_jong[c - 0xA1] if 0xA1 <= c <= 0xBE else _none
    if cho == _none or jung == _none or jong == _none:
        return None
    return 0xAC00 + cho * 588 + jung * 28 + jong


def _euc_kr_decode(st, d, i, n, out):
    ksx1001 = kr()[0]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        if c == 0xA4 and d[i + 1] == 0xD4:
            if n - i < 8:
                return _toofew, i
            u = _makeup(d, i)
            if u is None:
                return 1, i
            out.append(chr(u))
            i += 8
            continue
        u = ksx1001.get((c ^ 0x80) << 8 | (d[i + 1] ^ 0x80))
        if u is None:
            return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


def _cp949_decode(st, d, i, n, out):
    ksx1001, ext = kr()[:2]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        u = ksx1001.get((c ^ 0x80) << 8 | (d[i + 1] ^ 0x80))
        if u is None:
            u = ext.get(c << 8 | d[i + 1])
            if u is None:
                return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


def _johab_encode(st, s, i, n, out, flags):
    enc = kr()[2]
    while i < n:
        c = ord(s[i])
        i += 1
        if c < 0x80:
            out.append(c)
            continue
        if 0xAC00 <= c <= 0xD7A3:
            c -= 0xAC00
            code = (0x8000 | _u2jo_cho[c // 588] << 10 | _u2jo_jung[c // 28 % 21] << 5
                    | _u2jo_jong[c % 28])
        elif 0x3131 <= c <= 0x3163:
            code = _u2jamo[c - 0x3131]
        else:
            code = enc.get(c) if c <= 0xFFFF else None
            if code is None:
                return 1, i - 1
            c1 = code >> 8
            c2 = code & 0xFF
            if not (0x21 <= c1 <= 0x2C or 0x4A <= c1 <= 0x7D) or not 0x21 <= c2 <= 0x7E:
                return 1, i - 1
            t1 = c1 - 0x21 + 0x1B2 if c1 < 0x4A else c1 - 0x21 + 0x197
            t2 = (0x5E if t1 & 1 else 0) + c2 - 0x21
            out += bytes((t1 >> 1, t2 + 0x31 if t2 < 0x4E else t2 + 0x43))
            continue
        out += bytes((code >> 8, code & 0xFF))
    return 0, i


def _johab_hangul(c, c2):
    c_cho = (c >> 2) & 0x1F
    c_jung = ((c << 3) | c2 >> 5) & 0x1F
    c_jong = c2 & 0x1F
    i_cho = _jo_cho[c_cho]
    i_jung = _jo_jung[c_jung]
    i_jong = _jo_jong[c_jong]
    if i_cho == _bad or i_jung == _bad or i_jong == _bad:
        return None
    if i_cho == _fill:
        if i_jung == _fill:
            return 0x3000 if i_jong == _fill else 0x3100 | _jamo_jong[c_jong]
        return 0x3100 | _jamo_jung[c_jung] if i_jong == _fill else None
    if i_jung == _fill:
        return 0x3100 | _jamo_cho[c_cho] if i_jong == _fill else None
    return 0xAC00 + i_cho * 588 + i_jung * 28 + (0 if i_jong == _fill else i_jong)


def _johab_decode(st, d, i, n, out):
    ksx1001 = kr()[0]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        c2 = d[i + 1]
        if c < 0xD8:
            u = _johab_hangul(c, c2)
        elif (c == 0xDF or c > 0xF9 or c2 < 0x31 or 0x80 <= c2 < 0x91 or c2 & 0x7F == 0x7F
              or (c == 0xDA and 0xA1 <= c2 <= 0xD3)):
            u = None
        else:
            t1 = 2 * (c - 0xD9) if c < 0xE0 else 2 * c - 0x197
            t2 = c2 - 0x31 if c2 < 0x91 else c2 - 0x43
            t1 = t1 + (0 if t2 < 0x5E else 1) + 0x21
            t2 = (t2 if t2 < 0x5E else t2 - 0x5E) + 0x21
            u = ksx1001.get((t1 & 0xFF) << 8 | (t2 & 0xFF))
        if u is None:
            return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


_codecs = {
    "euc_kr": (_euc_kr_encode, _euc_kr_decode),
    "cp949": (_cp949_encode, _cp949_decode),
    "johab": (_johab_encode, _johab_decode),
}


def getcodec(encoding):
    if not isinstance(encoding, str):
        raise TypeError("encoding name must be a string.")
    found = _codecs.get(encoding)
    if found is None:
        raise LookupError("no such codec is supported.")
    return _mbc.__create_codec(_mbc._Codec(encoding, found[0], found[1]))
