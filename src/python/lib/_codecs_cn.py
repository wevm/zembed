"""The Chinese codecs of CPython's `_codecs_cn`: GB2312, GBK, GB18030 and HZ.

Each codec consults the tables of `cjk.bin` in the order of CPython's C codec, so outputs
and error spans match. GBK maps three codes apart from GB2312: 0xA1A4 to U+00B7, 0xA1AA to
U+2014 and 0xA844 to U+2015.
"""
import _bisect
import _multibytecodec as _mbc

_toofew = _mbc.toofew
_t = {}
_gbk_dec = {0xA1AA: 0x2014, 0xA844: 0x2015, 0xA1A4: 0xB7}
_gbk_enc = {0x2014: 0xA1AA, 0x2015: 0xA844, 0xB7: 0xA1A4}


def gb():
    """GB2312 and GBK extension decoding, and their encoding with 0x8000 on GBK codes."""
    found = _t.get("gb")
    if found is None:
        gb2312, gbkext, diff = _mbc.table(3)
        enc = _mbc.patch(_mbc.inverse(gbkext, 0, _mbc.inverse(gb2312)), diff)
        found = _t["gb"] = (gb2312, gbkext, enc)
    return found


def _gb18030():
    found = _t.get("gb18030")
    if found is None:
        dec, diff, ranges = _mbc.table(4)
        found = _t["gb18030"] = (dec, _mbc.patch(_mbc.inverse(dec), diff), ranges[0::2],
                                 ranges[1::2])
    return found


def _gb2312_encode(st, s, i, n, out, flags):
    enc = gb()[2]
    while i < n:
        c = ord(s[i])
        if c < 0x80:
            out.append(c)
        else:
            code = enc.get(c)
            if code is None or code & 0x8000:
                return 1, i
            out += bytes(((code >> 8) | 0x80, (code & 0xFF) | 0x80))
        i += 1
    return 0, i


def _gb2312_decode(st, d, i, n, out):
    dec = gb()[0]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        u = dec.get((c ^ 0x80) << 8 | (d[i + 1] ^ 0x80))
        if u is None:
            return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


def _gbk_code(c, enc):
    code = _gbk_enc.get(c)
    if code is None and c != 0x30FB:
        code = enc.get(c)
    return code


def _gbk_encode(st, s, i, n, out, flags, ext=None):
    enc = gb()[2]
    while i < n:
        c = ord(s[i])
        i += 1
        if c < 0x80:
            out.append(c)
            continue
        if c > 0xFFFF:
            if ext is None:
                return 1, i - 1
            tc = c - 0x10000
            out += bytes((tc // 12600 + 0x90, tc // 1260 % 10 + 0x30, tc // 10 % 126 + 0x81,
                          tc % 10 + 0x30))
            continue
        code = _gbk_code(c, enc)
        if code is None and ext is not None:
            code = ext[1].get(c)
            if code is None:
                if not _four(c, ext, out):
                    return 1, i - 1
                continue
        if code is None:
            return 1, i - 1
        out.append((code >> 8) | 0x80)
        out.append(code & 0xFF if code & 0x8000 else (code & 0xFF) | 0x80)
    return 0, i


def _four(c, ext, out):
    """Appends the four-byte GB18030 form of BMP code point `c`, if a range holds it."""
    firsts = ext[2]
    k = _bisect.bisect_right(firsts, c) - 1
    if k < 0:
        return False
    end = ext[3][k + 1] if k + 1 < len(firsts) else 39420
    tc = ext[3][k] + c - firsts[k]
    if tc >= end:
        return False
    out += bytes((tc // 12600 + 0x81, tc // 1260 % 10 + 0x30, tc // 10 % 126 + 0x81,
                  tc % 10 + 0x30))
    return True


def _gbk_char(c, c2, dec):
    code = c << 8 | c2
    u = _gbk_dec.get(code)
    if u is None:
        u = dec[0].get(code & 0x7F7F) if c >= 0x80 and c2 >= 0x80 else None
        if u is None:
            u = dec[1].get(code)
    return u


def _gbk_decode(st, d, i, n, out):
    dec = gb()
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        u = _gbk_char(c, d[i + 1], dec)
        if u is None:
            return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


def _gb18030_encode(st, s, i, n, out, flags):
    return _gbk_encode(st, s, i, n, out, flags, _gb18030())


def _gb18030_decode(st, d, i, n, out):
    dec = gb()
    ext = _gb18030()
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if n - i < 2:
            return _toofew, i
        c2 = d[i + 1]
        if 0x30 <= c2 <= 0x39:
            if n - i < 4:
                return _toofew, i
            u = _four_char(c, c2, d[i + 2], d[i + 3], ext)
            if u is None:
                return 1, i
            out.append(chr(u))
            i += 4
            continue
        u = _gbk_char(c, c2, dec)
        if u is None:
            u = ext[0].get(c << 8 | c2)
            if u is None:
                return 1, i
        out.append(chr(u))
        i += 2
    return 0, i


def _four_char(c, c2, c3, c4, ext):
    if not 0x81 <= c <= 0xFE or not 0x81 <= c3 <= 0xFE or not 0x30 <= c4 <= 0x39:
        return None
    c -= 0x81
    rest = (c2 - 0x30) * 1260 + (c3 - 0x81) * 10 + c4 - 0x30
    if c < 4:
        lseq = c * 12600 + rest
        if lseq < 39420:
            k = _bisect.bisect_right(ext[3], lseq) - 1
            return ext[2][k] + lseq - ext[3][k]
    elif c >= 15:
        u = 0x10000 + (c - 15) * 12600 + rest
        if u <= 0x10FFFF:
            return u
    return None


def _hz_init(st):
    st[0] = 0


def _hz_reset(st, out):
    if st[0]:
        out += b"~}"
        st[0] = 0


def _hz_decreset(st):
    st[0] = 0


def _hz_encode(st, s, i, n, out, flags):
    enc = gb()[2]
    while i < n:
        c = ord(s[i])
        if c < 0x80:
            if st[0]:
                out += b"~}"
                st[0] = 0
            out.append(c)
            if c == 0x7E:
                out.append(0x7E)
            i += 1
            continue
        code = enc.get(c)
        if code is None or code & 0x8000:
            return 1, i
        if st[0] == 0:
            out += b"~{"
            st[0] = 1
        out += bytes((code >> 8, code & 0xFF))
        i += 1
    return 0, i


def _hz_decode(st, d, i, n, out):
    dec = gb()[0]
    while i < n:
        c = d[i]
        if c == 0x7E:
            if n - i < 2:
                return _toofew, i
            c2 = d[i + 1]
            if c2 == 0x7E and st[0] == 0:
                out.append("~")
            elif c2 == 0x7B and st[0] == 0:
                st[0] = 1
            elif c2 == 0x7D and st[0] == 1:
                st[0] = 0
            elif c2 != 0x0A or st[0] != 0:
                return 1, i
            i += 2
        elif c & 0x80:
            return 1, i
        elif st[0] == 0:
            out.append(chr(c))
            i += 1
        else:
            if n - i < 2:
                return _toofew, i
            u = dec.get(c << 8 | d[i + 1])
            if u is None:
                return 1, i
            out.append(chr(u))
            i += 2
    return 0, i


_codecs = {
    "gb2312": (_gb2312_encode, _gb2312_decode, None),
    "gbk": (_gbk_encode, _gbk_decode, None),
    "gb18030": (_gb18030_encode, _gb18030_decode, None),
    "hz": (_hz_encode, _hz_decode, (_hz_init, _hz_reset, _hz_init, _hz_decreset)),
}


def getcodec(encoding):
    if not isinstance(encoding, str):
        raise TypeError("encoding name must be a string.")
    found = _codecs.get(encoding)
    if found is None:
        raise LookupError("no such codec is supported.")
    return _mbc.__create_codec(_mbc._Codec(encoding, *found))
