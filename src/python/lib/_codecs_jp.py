"""The Japanese codecs of CPython's `_codecs_jp`: Shift_JIS, CP932, EUC-JP and the JIS X 0213
codecs, which `_codecs_iso2022` shares.

Each codec consults the tables of `cjk.bin` in the order of CPython's C codec, so outputs
and error spans match. The `euc_jisx0213` and `shift_jisx0213` codecs emulate JIS X 0213:2000.
"""
import _multibytecodec as _mbc

_toofew = _mbc.toofew
_flush = _mbc.flush
multic = 0xFFFE
_t = {}
# JIS X 0213:2004 added these code points, which the 2000 edition cannot encode.
emu_bmp = frozenset((0x9B1C, 0x4FF1, 0x525D, 0x541E, 0x5653, 0x59F8, 0x5C5B, 0x5E77, 0x7626,
                     0x7E6B))
# JIS X 0213:2004 assigned these plane 1 codes, which the 2000 edition leaves undefined.
emu_plane1 = frozenset((0x2E21, 0x2F7E, 0x4F54, 0x4F7E, 0x7427, 0x7E7A, 0x7E7B, 0x7E7C,
                        0x7E7D, 0x7E7E))


def jis():
    """JIS X 0208 and JIS X 0212 decoding, and their encoding with 0x8000 on JIS X 0212."""
    found = _t.get("jis")
    if found is None:
        d208, d212, diff = _mbc.table(0)
        enc = _mbc.patch(_mbc.inverse(d212, 0x8000, _mbc.inverse(d208)), diff)
        found = _t["jis"] = (d208, d212, enc)
    return found


def _cp932():
    found = _t.get("cp932")
    if found is None:
        dec, diff = _mbc.table(1)
        found = _t["cp932"] = (dec, _mbc.patch(_mbc.inverse(dec), diff))
    return found


def x0213():
    """Plane 1 and plane 2 decoding, the pairs both ways, and BMP and other encoding."""
    found = _t.get("x0213")
    if found is None:
        x1, x2, flat, bmp_diff, emp_diff = _mbc.table(2)
        pair_dec = {}
        pair_enc = {}
        for k in range(0, len(flat), 3):
            pair_enc[flat[k + 1] << 16 | flat[k + 2]] = flat[k]
            if flat[k + 2]:
                pair_dec[flat[k]] = chr(flat[k + 1]) + chr(flat[k + 2])
        bmp = {}
        emp = {}
        for flag, table in ((0, x1), (0x8000, x2)):
            for code, u in table.items():
                into = bmp if u < 0x10000 else emp
                if u not in into:
                    into[u] = code | flag
        found = _t["x0213"] = (x1, x2, pair_dec, pair_enc, _mbc.patch(bmp, bmp_diff),
                               _mbc.patch(emp, emp_diff))
    return found


def pair_code(t, c, c2):
    """The code of `c` before `c2`, or None. A modifier past the BMP forms no pair."""
    if c2 < 0x10000:
        return t[3].get(c << 16 | c2)
    return None


def _multic(t, c, s, i, n, flags):
    """The code and length of a pair's first character `c`, or an error for the step."""
    if n - i < 2:
        if not flags & _flush:
            return None, _toofew
        return t[3].get(c << 16), 1
    c2 = ord(s[i + 1])
    code = pair_code(t, c, c2)
    if code is None:
        return t[3].get(c << 16), 1
    return code, 2 if c2 else 1


def _cp932_encode(st, s, i, n, out, flags):
    common = jis()[2]
    ext = _cp932()[1]
    while i < n:
        c = ord(s[i])
        if c <= 0x80:
            out.append(c)
        elif 0xFF61 <= c <= 0xFF9F:
            out.append(c - 0xFEC0)
        elif 0xF8F0 <= c <= 0xF8F3:
            out.append(0xA0 if c == 0xF8F0 else c - 0xF8F1 + 0xFD)
        elif c > 0xFFFF:
            return 1, i
        elif c in ext:
            code = ext[c]
            out += bytes((code >> 8, code & 0xFF))
        elif c in common:
            code = common[c]
            if code & 0x8000:
                return 1, i
            out += _sjis(code)
        elif 0xE000 <= c < 0xE758:
            c1, c2 = divmod(c - 0xE000, 188)
            out += bytes((c1 + 0xF0, c2 + 0x40 if c2 < 0x3F else c2 + 0x41))
        else:
            return 1, i
        i += 1
    return 0, i


def _sjis(code):
    c1 = code >> 8
    c2 = (0x5E if (c1 - 0x21) & 1 else 0) + (code & 0xFF) - 0x21
    c1 = (c1 - 0x21) >> 1
    return bytes((c1 + 0x81 if c1 < 0x1F else c1 + 0xC1, c2 + 0x40 if c2 < 0x3F else c2 + 0x41))


def _unsjis(c, c2):
    """The JIS X 0208 code of a valid Shift_JIS pair."""
    c = c - 0x81 if c < 0xE0 else c - 0xC1
    c2 = c2 - 0x40 if c2 < 0x80 else c2 - 0x41
    return (2 * c + (0 if c2 < 0x5E else 1) + 0x21) << 8 | (c2 if c2 < 0x5E else c2 - 0x5E) + 0x21


def _bad_trail(c2):
    return c2 < 0x40 or 0x7E < c2 < 0x80 or c2 > 0xFC


def _cp932_decode(st, d, i, n, out):
    d208 = jis()[0]
    ext = _cp932()[0]
    while i < n:
        c = d[i]
        if c <= 0x80:
            out.append(chr(c))
        elif 0xA0 <= c <= 0xDF:
            out.append("\uf8f0" if c == 0xA0 else chr(0xFEC0 + c))
        elif c >= 0xFD:
            out.append(chr(0xF8F1 - 0xFD + c))
        else:
            if n - i < 2:
                return _toofew, i
            c2 = d[i + 1]
            u = ext.get(c << 8 | c2)
            if u is not None:
                out.append(chr(u))
            elif 0x81 <= c <= 0x9F or 0xE0 <= c <= 0xEA:
                if _bad_trail(c2):
                    return 1, i
                u = d208.get(_unsjis(c, c2))
                if u is None:
                    return 1, i
                out.append(chr(u))
            elif 0xF0 <= c <= 0xF9 and not _bad_trail(c2):
                out.append(chr(0xE000 + 188 * (c - 0xF0) + (c2 - 0x40 if c2 < 0x80 else c2 - 0x41)))
            else:
                return 1, i
            i += 1
        i += 1
    return 0, i


def _ej_code(c, s, i, n, flags, emu):
    """The JIS X 0213 or JIS X 0212 code of EUC-JIS-2004, and the input it takes."""
    common = jis()[2]
    t = x0213()
    if c > 0xFFFF:
        if c >> 16 != 2 or (emu and c == 0x20B9F):
            return None, 1
        return t[5].get(c), 1
    if emu and c in emu_bmp:
        return None, 1
    if emu and c == 0x9B1D:
        return 0xFD3B, 1
    code = t[4].get(c)
    if code == multic:
        return _multic(t, c, s, i, n, flags)
    if code is None:
        code = common.get(c)
    if code is None and 0xFF61 <= c <= 0xFF9F:
        return 0x8E00 | (c - 0xFEC0), 1
    if code is None and c == 0xFF3C:
        code = 0x2140
    elif code is None and c == 0xFF5E:
        code = 0x2232
    return code, 1


def _ej_encode(st, s, i, n, out, flags, emu=False):
    while i < n:
        c = ord(s[i])
        if c < 0x80:
            out.append(c)
            i += 1
            continue
        code, size = _ej_code(c, s, i, n, flags, emu)
        if code is None:
            return size, i
        if code >> 8 == 0x8E:
            out += bytes((0x8E, code & 0xFF))
        elif code & 0x8000:
            out += bytes((0x8F, code >> 8, (code & 0xFF) | 0x80))
        else:
            out += bytes(((code >> 8) | 0x80, (code & 0xFF) | 0x80))
        i += size
    return 0, i


def _ej_encode_2000(st, s, i, n, out, flags):
    return _ej_encode(st, s, i, n, out, flags, True)


def plane1(code, emu):
    """A JIS X 0213 plane 1 character after JIS X 0208, or None."""
    if emu and code in emu_plane1:
        return None
    u = jis()[0].get(code)
    if u is not None:
        return chr(u)
    t = x0213()
    u = t[0].get(code)
    if u is not None:
        return chr(u)
    return t[2].get(code)


def _ej_decode(st, d, i, n, out, emu=False):
    d212 = jis()[1]
    t = x0213()
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
        elif c == 0x8E:
            if n - i < 2:
                return _toofew, i
            if not 0xA1 <= d[i + 1] <= 0xDF:
                return 1, i
            out.append(chr(0xFEC0 + d[i + 1]))
            i += 2
        elif c == 0x8F:
            if n - i < 3:
                return _toofew, i
            code = (d[i + 1] ^ 0x80) << 8 | (d[i + 2] ^ 0x80)
            u = 0x9B1D if emu and code == 0x7D3B else t[1].get(code, d212.get(code))
            if u is None:
                return 1, i
            out.append(chr(u))
            i += 3
        else:
            if n - i < 2:
                return _toofew, i
            code = (c ^ 0x80) << 8 | (d[i + 1] ^ 0x80)
            if emu and code in emu_plane1:
                return 2, i
            u = "\uff3c" if code == 0x2140 else "\uff5e" if code == 0x2232 else None
            if u is None:
                u = plane1(code, False)
            if u is None:
                return 1, i
            out.append(u)
            i += 2
    return 0, i


def _ej_decode_2000(st, d, i, n, out):
    return _ej_decode(st, d, i, n, out, True)


def _euc_jp_encode(st, s, i, n, out, flags):
    common = jis()[2]
    while i < n:
        c = ord(s[i])
        i += 1
        if c < 0x80:
            out.append(c)
            continue
        code = common.get(c) if c <= 0xFFFF else None
        if code is None:
            if 0xFF61 <= c <= 0xFF9F:
                out += bytes((0x8E, c - 0xFEC0))
                continue
            if c == 0xA5 or c == 0x203E:
                out.append(0x5C if c == 0xA5 else 0x7E)
                continue
            if c != 0xFF3C:
                return 1, i - 1
            code = 0x2140
        if code & 0x8000:
            out += bytes((0x8F, code >> 8, (code & 0xFF) | 0x80))
        else:
            out += bytes(((code >> 8) | 0x80, (code & 0xFF) | 0x80))
    return 0, i


def _euc_jp_decode(st, d, i, n, out):
    d208, d212 = jis()[:2]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
            i += 1
            continue
        if c == 0x8E:
            if n - i < 2:
                return _toofew, i
            if not 0xA1 <= d[i + 1] <= 0xDF:
                return 1, i
            out.append(chr(0xFEC0 + d[i + 1]))
            i += 2
        elif c == 0x8F:
            if n - i < 3:
                return _toofew, i
            u = d212.get((d[i + 1] ^ 0x80) << 8 | (d[i + 2] ^ 0x80))
            if u is None:
                return 1, i
            out.append(chr(u))
            i += 3
        else:
            if n - i < 2:
                return _toofew, i
            if c == 0xA1 and d[i + 1] == 0xC0:
                u = 0xFF3C
            else:
                u = d208.get((c ^ 0x80) << 8 | (d[i + 1] ^ 0x80))
                if u is None:
                    return 1, i
            out.append(chr(u))
            i += 2
    return 0, i


def _sjis_encode(st, s, i, n, out, flags):
    common = jis()[2]
    while i < n:
        c = ord(s[i])
        if c < 0x80 or 0xFF61 <= c <= 0xFF9F or c == 0xA5 or c == 0x203E:
            out.append(0x5C if c == 0xA5 else 0x7E if c == 0x203E else c if c < 0x80
                       else c - 0xFEC0)
        elif c > 0xFFFF:
            return 1, i
        else:
            code = common.get(c)
            if code is None and c == 0xFF3C:
                code = 0x2140
            if code is None or code & 0x8000:
                return 1, i
            out += _sjis(code)
        i += 1
    return 0, i


def _sjis_decode(st, d, i, n, out):
    d208 = jis()[0]
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append(chr(c))
        elif 0xA1 <= c <= 0xDF:
            out.append(chr(0xFEC0 + c))
        elif 0x81 <= c <= 0x9F or 0xE0 <= c <= 0xEA:
            if n - i < 2:
                return _toofew, i
            if _bad_trail(d[i + 1]):
                return 1, i
            code = _unsjis(c, d[i + 1])
            u = 0xFF3C if code == 0x2140 else d208.get(code)
            if u is None:
                return 1, i
            out.append(chr(u))
            i += 1
        else:
            return 1, i
        i += 1
    return 0, i


def _s2004_code(c, s, i, n, flags, emu):
    if c > 0xFFFF:
        if c >> 16 != 2 or (emu and c == 0x20B9F):
            return None, 1
        return x0213()[5].get(c), 1
    if emu and c in emu_bmp:
        return None, 1
    if emu and c == 0x9B1D:
        return 0xFD3B, 1
    t = x0213()
    code = t[4].get(c)
    if code == multic:
        return _multic(t, c, s, i, n, flags)
    if code is None:
        code = jis()[2].get(c)
        if code is not None and code & 0x8000:
            code = None
    return code, 1


def _s2004_encode(st, s, i, n, out, flags, emu=False):
    while i < n:
        c = ord(s[i])
        if (c < 0x80 and c != 0x5C and c != 0x7E) or c == 0xA5 or c == 0x203E:
            out.append(0x5C if c == 0xA5 else 0x7E if c == 0x203E else c)
            i += 1
            continue
        if 0xFF61 <= c <= 0xFF9F:
            out.append(c - 0xFEC0)
            i += 1
            continue
        code, size = _s2004_code(c, s, i, n, flags, emu)
        if code is None:
            return size, i
        c1 = code >> 8
        c2 = (code & 0xFF) - 0x21
        if c1 & 0x80:
            c1 -= 0x87 if c1 >= 0xEE else 0x49 if c1 >= 0xAC or c1 == 0xA8 else 0x43
        else:
            c1 -= 0x21
        if c1 & 1:
            c2 += 0x5E
        c1 >>= 1
        out += bytes((c1 + (0x81 if c1 < 0x1F else 0xC1), c2 + (0x40 if c2 < 0x3F else 0x41)))
        i += size
    return 0, i


def _s2004_encode_2000(st, s, i, n, out, flags):
    return _s2004_encode(st, s, i, n, out, flags, True)


def _s2004_decode(st, d, i, n, out, emu=False):
    t = x0213()
    while i < n:
        c = d[i]
        if c < 0x80:
            out.append("\xa5" if c == 0x5C else "\u203e" if c == 0x7E else chr(c))
        elif 0xA1 <= c <= 0xDF:
            out.append(chr(0xFEC0 + c))
        elif 0x81 <= c <= 0x9F or 0xE0 <= c <= 0xFC:
            if n - i < 2:
                return _toofew, i
            c2 = d[i + 1]
            if _bad_trail(c2):
                return 1, i
            c1 = c - 0x81 if c < 0xE0 else c - 0xC1
            c2 = c2 - 0x40 if c2 < 0x80 else c2 - 0x41
            c1 = 2 * c1 + (0 if c2 < 0x5E else 1)
            c2 = (c2 if c2 < 0x5E else c2 - 0x5E) + 0x21
            if c1 < 0x5E:
                if emu and ((c1 + 0x21) << 8 | c2) in emu_plane1:
                    return 2, i
                u = plane1((c1 + 0x21) << 8 | c2, False)
            else:
                c1 += 0x07 if c1 >= 0x67 else -0x37 if c1 >= 0x63 or c1 == 0x5F else -0x3D
                if emu and c1 == 0x7D and c2 == 0x3B:
                    u = "\u9b1d"
                else:
                    u = t[1].get(c1 << 8 | c2)
                    u = None if u is None else chr(u)
            if u is None:
                return 1, i
            out.append(u)
            i += 1
        else:
            return 1, i
        i += 1
    return 0, i


def _s2004_decode_2000(st, d, i, n, out):
    return _s2004_decode(st, d, i, n, out, True)


_codecs = {
    "shift_jis": (_sjis_encode, _sjis_decode),
    "cp932": (_cp932_encode, _cp932_decode),
    "euc_jp": (_euc_jp_encode, _euc_jp_decode),
    "shift_jis_2004": (_s2004_encode, _s2004_decode),
    "euc_jis_2004": (_ej_encode, _ej_decode),
    "euc_jisx0213": (_ej_encode_2000, _ej_decode_2000),
    "shift_jisx0213": (_s2004_encode_2000, _s2004_decode_2000),
}


def getcodec(encoding):
    if not isinstance(encoding, str):
        raise TypeError("encoding name must be a string.")
    found = _codecs.get(encoding)
    if found is None:
        raise LookupError("no such codec is supported.")
    return _mbc.__create_codec(_mbc._Codec(encoding, found[0], found[1]))
