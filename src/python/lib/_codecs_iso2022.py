"""The ISO-2022 codecs of CPython's `_codecs_iso2022`: ISO-2022-KR and the ISO-2022-JP family.

The state keeps the character sets designated to G0 to G3 in bytes 0 to 3 and the flags in
byte 4, as CPython does. A designation is a character set with its plane, width, decoder
and encoder, and each codec tries its designations in CPython's order. An unknown character
set in a restored state makes the next graphic byte an illegal sequence.
"""
import _codecs_cn
import _codecs_jp
import _codecs_kr
import _multibytecodec as _mbc

_toofew = _mbc.toofew
_unmap = 0xFFFF
_multiple = 0xFFFE
_shifted = 1
_through = 2
_no_shift = 1
_use_g2 = 2
_ext = 4
_ascii = 0x42


def _escend(c):
    return 0x41 <= c <= 0x5A or c == 0x40


def _ksx1001_dec(d, i):
    u = _codecs_kr.kr()[0].get(d[i] << 8 | d[i + 1])
    return None if u is None else chr(u)


def _ksx1001_enc(data, length):
    code = _codecs_kr.kr()[2].get(data[0]) if data[0] < 0x10000 else None
    if code is None or code & 0x8000:
        return _unmap, length
    return code, length


def _jisx0208_dec(d, i):
    code = d[i] << 8 | d[i + 1]
    if code == 0x2140:
        return "\uff3c"
    u = _codecs_jp.jis()[0].get(code)
    return None if u is None else chr(u)


def _jisx0208_enc(data, length):
    c = data[0]
    if c == 0xFF3C:
        return 0x2140, length
    code = _codecs_jp.jis()[2].get(c) if c < 0x10000 else None
    if code is None or code & 0x8000:
        return _unmap, length
    return code, length


def _jisx0212_dec(d, i):
    u = _codecs_jp.jis()[1].get(d[i] << 8 | d[i + 1])
    return None if u is None else chr(u)


def _jisx0212_enc(data, length):
    code = _codecs_jp.jis()[2].get(data[0]) if data[0] < 0x10000 else None
    if code is None or not code & 0x8000:
        return _unmap, length
    return code & 0x7FFF, length


def _x0213_1_dec(d, i, emu=False):
    code = d[i] << 8 | d[i + 1]
    if code == 0x2140:
        return "\uff3c"
    return _codecs_jp.plane1(code, emu)


def _x0213_1_dec_2000(d, i):
    return _x0213_1_dec(d, i, True)


def _x0213_2_dec(d, i):
    u = _codecs_jp.x0213()[1].get(d[i] << 8 | d[i + 1])
    return None if u is None else chr(u)


def _x0213(data, length, emu):
    """CPython's `jisx0213_encoder`: a code, `_multiple` or `_unmap`, and the length used."""
    jp = _codecs_jp
    t = jp.x0213()
    c = data[0]
    if length == 1:
        if c >= 0x10000:
            if c >> 16 == 2 and not (emu and c == 0x20B9F):
                return t[5].get(c, _unmap), length
            return _unmap, length
        if emu and c in jp.emu_bmp:
            return _unmap, length
        if emu and c == 0x9B1D:
            return 0xFD3B, length
        code = t[4].get(c)
        if code is not None:
            return (_multiple if code == jp.multic else code), length
        code = jp.jis()[2].get(c)
        if code is None or code & 0x8000:
            return _unmap, length
        return code, length
    if length == 2 and data[1] != 0:
        code = jp.pair_code(t, c, data[1])
        if code is not None:
            return code, length
    if length in (2, -1):
        return t[3].get(c << 16, _unmap), 1
    return _unmap, length


def _plane1_enc(emu):
    def enc(data, length):
        code, length = _x0213(data, length, emu)
        if code != _unmap and code != _multiple and code & 0x8000:
            return _unmap, length
        return code, length
    return enc


def _paironly_enc(emu):
    def enc(data, length):
        first = length
        code, length = _x0213(data, length, emu)
        if first == 1:
            return (_multiple if code == _multiple else _unmap), length
        if first == 2 and length == 2:
            return code, length
        return _unmap, length
    return enc


def _plane2_enc(emu):
    def enc(data, length):
        code, length = _x0213(data, length, emu)
        if code == _unmap or code == _multiple:
            return code, length
        if code & 0x8000:
            return code & 0x7FFF, length
        return _unmap, length
    return enc


def _jisx0201_r_dec(d, i):
    c = d[i]
    if c == 0x5C:
        return "\xa5"
    if c == 0x7E:
        return "\u203e"
    return chr(c) if c < 0x80 else None


def _jisx0201_r_enc(data, length):
    c = data[0]
    if c < 0x80 and c != 0x5C and c != 0x7E:
        return c, length
    if c == 0xA5:
        return 0x5C, length
    if c == 0x203E:
        return 0x7E, length
    return _unmap, length


def _jisx0201_k_dec(d, i):
    c = d[i] ^ 0x80
    return chr(0xFEC0 + c) if 0xA1 <= c <= 0xDF else None


def _jisx0201_k_enc(data, length):
    c = data[0]
    if 0xFF61 <= c <= 0xFF9F:
        return c - 0xFEC0 - 0x80, length
    return _unmap, length


def _gb2312_dec(d, i):
    u = _codecs_cn.gb()[0].get(d[i] << 8 | d[i + 1])
    return None if u is None else chr(u)


def _gb2312_enc(data, length):
    code = _codecs_cn.gb()[2].get(data[0]) if data[0] < 0x10000 else None
    if code is None or code & 0x8000:
        return _unmap, length
    return code, length


def _dummy_dec(d, i):
    return None


def _dummy_enc(data, length):
    return _unmap, length


_ksx1001_g0 = (0xC3, 0, 2, _ksx1001_dec, _ksx1001_enc)
_ksx1001_g1 = (0xC3, 1, 2, _ksx1001_dec, _ksx1001_enc)
_jisx0201_r = (0x4A, 0, 1, _jisx0201_r_dec, _jisx0201_r_enc)
_jisx0201_k = (0x49, 0, 1, _jisx0201_k_dec, _jisx0201_k_enc)
_jisx0208 = (0xC2, 0, 2, _jisx0208_dec, _jisx0208_enc)
_jisx0208_o = (0xC0, 0, 2, _jisx0208_dec, _jisx0208_enc)
_jisx0212 = (0xC4, 0, 2, _jisx0212_dec, _jisx0212_enc)
_gb2312 = (0xC1, 0, 2, _gb2312_dec, _gb2312_enc)
_iso8859_1 = (0x41, 2, 1, _dummy_dec, _dummy_enc)
_iso8859_7 = (0x46, 2, 1, _dummy_dec, _dummy_enc)
_configs = {
    "iso2022_kr": (0, (_ksx1001_g1,)),
    "iso2022_jp": (_no_shift | _ext, (_jisx0208, _jisx0201_r, _jisx0208_o)),
    "iso2022_jp_1": (_no_shift | _ext, (_jisx0208, _jisx0212, _jisx0201_r, _jisx0208_o)),
    "iso2022_jp_2": (_no_shift | _use_g2 | _ext, (_jisx0208, _jisx0212, _ksx1001_g0, _gb2312,
                                                  _jisx0201_r, _jisx0208_o, _iso8859_1,
                                                  _iso8859_7)),
    "iso2022_jp_2004": (_no_shift | _ext, (
        (0xD1, 0, 2, _x0213_1_dec, _paironly_enc(False)), _jisx0208,
        (0xD1, 0, 2, _x0213_1_dec, _plane1_enc(False)),
        (0xD0, 0, 2, _x0213_2_dec, _plane2_enc(False)))),
    "iso2022_jp_3": (_no_shift | _ext, (
        (0xCF, 0, 2, _x0213_1_dec_2000, _paironly_enc(True)), _jisx0208,
        (0xCF, 0, 2, _x0213_1_dec_2000, _plane1_enc(True)),
        (0xD0, 0, 2, _x0213_2_dec, _plane2_enc(True)))),
    "iso2022_jp_ext": (_no_shift | _ext, (_jisx0208, _jisx0212, _jisx0201_r, _jisx0201_k,
                                          _jisx0208_o)),
}


def _encinit(st):
    st[4] = 0
    st[0] = _ascii
    st[1] = _ascii


def _encreset(st, out):
    if st[4] & _shifted:
        out.append(0x0F)
        st[4] &= ~_shifted
    if st[0] != _ascii:
        out += b"\x1b(B"
        st[0] = _ascii


def _decinit(st):
    st[4] = 0
    st[0] = _ascii
    st[1] = _ascii
    st[2] = _ascii


def _decreset(st):
    st[0] = _ascii
    st[4] &= ~_shifted


def _find(dsgs, c, s, i, n, flags):
    """The designation that encodes `s[i]`, its code and the input it takes, or an error."""
    for dsg in dsgs:
        data = [c, 0]
        code, length = dsg[4](data, 1)
        if code == _multiple:
            if n - i < 2:
                if not flags & _mbc.flush:
                    return None, _toofew, 0
                length = -1
            else:
                data[1] = ord(s[i + 1])
                length = 2
            code, length = dsg[4](data, length)
            if code != _unmap:
                return dsg, code, length
        elif code != _unmap:
            return dsg, code, 1
    return None, 1, 0


def _designate(st, dsg, out):
    mark = dsg[0]
    if dsg[1] == 0:
        if st[4] & _shifted:
            out.append(0x0F)
            st[4] &= ~_shifted
        if st[0] != mark:
            if dsg[2] == 1:
                out += bytes((0x1B, 0x28, mark & 0x7F))
            elif mark == 0xC2:
                out += bytes((0x1B, 0x24, mark & 0x7F))
            else:
                out += bytes((0x1B, 0x24, 0x28, mark & 0x7F))
            st[0] = mark
        return True
    if dsg[1] == 1:
        if st[1] != mark:
            if dsg[2] == 1:
                out += bytes((0x1B, 0x29, mark & 0x7F))
            else:
                out += bytes((0x1B, 0x24, 0x29, mark & 0x7F))
            st[1] = mark
        if not st[4] & _shifted:
            out.append(0x0E)
            st[4] |= _shifted
        return True
    return False


def _encoder(dsgs):
    # Only the JIS X 0213 designations encode code points past the BMP.
    wide = any(dsg[0] in (0xCF, 0xD0, 0xD1) for dsg in dsgs)

    def encode(st, s, i, n, out, flags):
        while i < n:
            c = ord(s[i])
            if c > 0xFFFF and not wide:
                return 1, i
            if c < 0x80:
                if st[0] != _ascii:
                    out += b"\x1b(B"
                    st[0] = _ascii
                if st[4] & _shifted:
                    out.append(0x0F)
                    st[4] &= ~_shifted
                out.append(c)
                i += 1
                continue
            dsg, code, size = _find(dsgs, c, s, i, n, flags)
            if dsg is None:
                return code, i
            if not _designate(st, dsg, out):
                return -3, i
            if dsg[2] == 1:
                out.append(code)
            else:
                out += bytes((code >> 8, code & 0xFF))
            i += size
        return 0, i
    return encode


def _escape(flags, dsgs, st, d, i, n):
    """Reads the escape sequence at `i` into the state, returning its length or an error.

    The result is a pair: 0 and the sequence's length, or `_toofew` or an error length.
    """
    esclen = 0
    k = 1
    while k < 16:
        if k >= n - i:
            return _toofew, 0
        if _escend(d[i + k]):
            esclen = k + 1
            break
        if flags & _ext and k + 1 < n - i and d[i + k] == 0x26 and d[i + k + 1] == 0x40:
            k += 2
        k += 1
    if esclen == 0:
        return 1, 0
    if esclen == 3:
        if d[i + 1] == 0x24:
            charset = d[i + 2] | 0x80
            g = 0
        else:
            charset = d[i + 2]
            g = {0x28: 0, 0x29: 1}.get(d[i + 1])
            if flags & _use_g2 and d[i + 1] == 0x2E:
                g = 2
            if g is None:
                return 3, 0
    elif esclen == 4:
        g = {0x28: 0, 0x29: 1}.get(d[i + 2])
        if d[i + 1] != 0x24 or g is None:
            return 4, 0
        charset = d[i + 3] | 0x80
    elif esclen == 6:
        if not flags & _ext or d[i + 3] != 0x1B or d[i + 4] != 0x24 or d[i + 5] != 0x42:
            return 6, 0
        charset = 0xC2
        g = 0
    else:
        return esclen, 0
    if charset != _ascii and all(dsg[0] != charset for dsg in dsgs):
        return esclen, 0
    st[g] = charset
    return 0, esclen


def _iso8859_7(c):
    if c < 0xA0:
        return c
    if c < 0xC0 and (0x288F3BC9 >> (c - 0xA0)) & 1:
        return c
    if 0xB4 <= c <= 0xFE and (c >= 0xD4 or (0xBFFFFD77 >> (c - 0xB4)) & 1):
        return 0x02D0 + c
    return {0xA1: 0x2018, 0xA2: 0x2019, 0xAF: 0x2015}.get(c)


def _g2(st, c, out):
    """Decodes byte `c` after a single shift to G2, or returns 3 for an illegal one."""
    if st[2] == 0x41:
        u = c + 0x80 if c < 0x80 else None
    elif st[2] == 0x46:
        u = _iso8859_7(c ^ 0x80)
    elif st[2] == _ascii:
        u = None if c & 0x80 else c
    else:
        return -3
    if u is None:
        return 3
    out.append(chr(u))
    return 0


def _decoder(flags, dsgs):
    def decode(st, d, i, n, out):
        while i < n:
            c = d[i]
            if st[4] & _through:
                out.append(chr(c))
                i += 1
                if _escend(c):
                    st[4] &= ~_through
                continue
            if c == 0x1B:
                if n - i < 2:
                    return _toofew, i
                c2 = d[i + 1]
                if c2 in (0x28, 0x29, 0x24, 0x2E, 0x26):
                    r, size = _escape(flags, dsgs, st, d, i, n)
                    if r != 0:
                        return r, i
                    i += size
                elif flags & _use_g2 and c2 == 0x4E:
                    if n - i < 3:
                        return _toofew, i
                    r = _g2(st, d[i + 2], out)
                    if r != 0:
                        return r, i
                    i += 3
                else:
                    out.append("\x1b")
                    st[4] |= _through
                    i += 1
                continue
            if (c == 0x0E or c == 0x0F) and not flags & _no_shift:
                st[4] = st[4] | _shifted if c == 0x0E else st[4] & ~_shifted
                i += 1
                continue
            if c == 0x0A:
                st[4] &= ~_shifted
            elif c >= 0x80:
                return 1, i
            elif c >= 0x20:
                charset = st[1] if st[4] & _shifted else st[0]
                if charset != _ascii:
                    r, size = _graphic(dsgs, charset, d, i, n, out)
                    if r != 0:
                        return r, i
                    i += size
                    continue
            out.append(chr(c))
            i += 1
        return 0, i
    return decode


def _graphic(dsgs, charset, d, i, n, out):
    """Decodes one character of `charset`: 0 and its width, or `_toofew` or an error length."""
    for dsg in dsgs:
        if dsg[0] == charset:
            if n - i < dsg[2]:
                return _toofew, 0
            u = dsg[3](d, i)
            if u is None:
                return dsg[2], 0
            out.append(u)
            return 0, dsg[2]
    return 1, 0


def getcodec(encoding):
    if not isinstance(encoding, str):
        raise TypeError("encoding name must be a string.")
    found = _configs.get(encoding)
    if found is None:
        raise LookupError("no such codec is supported.")
    flags, dsgs = found
    state = (_encinit, _encreset, _decinit, _decreset)
    return _mbc.__create_codec(_mbc._Codec(encoding, _encoder(dsgs), _decoder(flags, dsgs),
                                           state))
