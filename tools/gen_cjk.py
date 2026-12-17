"""Write `src/python/cjk.bin`, the mapping tables of the CJK codecs, from CPython 3.15.

Run it from the repository root with the oracle interpreter:

    ~/.local/bin/python3.15 tools/gen_cjk.py

The script probes the oracle's own codecs (`_codecs_jp`, `_codecs_cn`, `_codecs_kr`,
`_codecs_tw`, `_codecs_hk` and `_codecs_iso2022`) byte sequence by byte sequence and code
point by code point. It rebuilds the character set tables that `src/python/lib/_cjk.py`
looks up, keeping only what changes a codec's output. The probes rely on the order in which
CPython's C codecs try their tables, which `_cjk.py` follows.

The file starts with the magic `cjk1` and a byte with the section count, then one u32
little-endian end offset per section. Each section is a zlib stream, which `_cjk.py`
inflates on the first use of a table in it. A plain section is a list of tables, each in
one of three shapes, and every integer is an unsigned LEB128 varint:

- A decoding table: a count, then per entry the code minus the previous code, then per
  entry the zigzag code point minus the previous code point. A code is `lead << 8 | trail`.
- An encoding table: a count, then per entry the code point minus the previous code point
  and the code. `_cjk.py` starts from the inverse of decoding tables, where the lowest code
  of a code point wins, and applies these entries. Code 0xFFFF removes a code point and
  code 0xFFFE marks the first character of a JIS X 0213 pair.
- A list: a count, then that many integers.
"""
import codecs
import sys
import zlib

assert sys.version_info[:2] == (3, 15), "run with the CPython 3.15 oracle"

NOCHAR = 0xFFFF
MULTIC = 0xFFFE
GRID = range(0x21, 0x7F)


def dec(encoding, data):
    try:
        return data.decode(encoding)
    except UnicodeDecodeError:
        return None


def enc(encoding, text):
    try:
        return text.encode(encoding)
    except UnicodeEncodeError:
        return None


def bmp():
    return [u for u in range(0x80, 0x10000) if not 0xD800 <= u < 0xE000]


def one(s):
    if s is not None and len(s) == 1:
        return ord(s)
    return None


def grid_probe(encoding, prefix, suffix=b"", add=0):
    out = {}
    for c1 in GRID:
        for c2 in GRID:
            s = dec(encoding, prefix + bytes([c1 + add, c2 + add]) + suffix)
            if s is not None:
                out[c1 << 8 | c2] = s
    return out


def inverse(table, flag=0, into=None):
    out = {} if into is None else into
    for code in sorted(table):
        out.setdefault(table[code], code | flag)
    return out


def diff(base, want):
    out = {}
    for u in sorted(set(base) | set(want)):
        if want.get(u) != base.get(u):
            out[u] = want.get(u, NOCHAR)
    return out


def layer(base, full, fallback, reach=None):
    """The entries over `base` that give a table checked before `fallback` the output `full`.

    An entry that `reach` rejects never decides an output, so it keeps the base's value.
    """
    want = {}
    for u in sorted(set(base) | set(full)):
        c = full.get(u)
        if reach is not None and not reach(u):
            if u in base:
                want[u] = base[u]
        elif c != fallback.get(u):
            assert c is not None, hex(u)
            want[u] = c
        elif u in base and base[u] == c:
            want[u] = c
    return diff(base, want)


def jis_tables():
    jisx0208 = {k: ord(v) for k, v in grid_probe("iso2022_jp", b"\x1b$B").items()}
    # The ISO-2022 decoder reads 0x2140 as U+FF3C before the table, so Shift_JIS-2004,
    # which has no such case, shows the table's own entry.
    jisx0208[0x2140] = ord(dec("shift_jis_2004", b"\x81\x5f"))
    jisx0212 = {k: ord(v) for k, v in grid_probe("iso2022_jp_1", b"\x1b$(D").items()}
    common = {}
    for u in bmp():
        b = enc("euc_jp", chr(u))
        if u == 0xFF3C or b is None or len(b) == 1 or b[0] == 0x8E:
            continue
        if len(b) == 2:
            common[u] = (b[0] & 0x7F) << 8 | (b[1] & 0x7F)
        else:
            common[u] = 0x8000 | (b[1] & 0x7F) << 8 | (b[2] & 0x7F)
    base = inverse(jisx0212, 0x8000, inverse(jisx0208))
    return jisx0208, jisx0212, common, diff(base, common)


def sjis_code(c1, c2):
    """The JIS X 0208 row and cell of a Shift_JIS pair, as the C decoders compute them."""
    c1 = c1 - 0x81 if c1 < 0xE0 else c1 - 0xC1
    c2 = c2 - 0x40 if c2 < 0x80 else c2 - 0x41
    row = 2 * c1 + (0 if c2 < 0x5E else 1) + 0x21
    cell = (c2 if c2 < 0x5E else c2 - 0x5E) + 0x21
    return row << 8 | cell


def sjis_bytes(code):
    c1 = code >> 8
    c2 = code & 0xFF
    c2 = (0x5E if (c1 - 0x21) & 1 else 0) + (c2 - 0x21)
    c1 = (c1 - 0x21) >> 1
    return bytes([c1 + 0x81 if c1 < 0x1F else c1 + 0xC1, c2 + 0x40 if c2 < 0x3F else c2 + 0x41])


def cp932_tables(jisx0208, common):
    decs = {}
    for c1 in list(range(0x81, 0xA0)) + list(range(0xE0, 0xFD)):
        for c2 in range(0x40, 0xFD):
            if c2 == 0x7F:
                continue
            u = one(dec("cp932", bytes([c1, c2])))
            if u is None:
                continue
            path = None
            if c1 <= 0xEA:
                path = jisx0208.get(sjis_code(c1, c2))
            elif 0xF0 <= c1 <= 0xF9:
                path = 0xE000 + 188 * (c1 - 0xF0) + (c2 - 0x40 if c2 < 0x80 else c2 - 0x41)
            if path != u:
                decs[c1 << 8 | c2] = u
    full = {}
    fallback = {}
    for u in bmp():
        b = enc("cp932", chr(u))
        if b is not None and len(b) == 2:
            full[u] = b[0] << 8 | b[1]
        code = common.get(u)
        if code is not None and code < 0x8000:
            b = sjis_bytes(code)
            fallback[u] = b[0] << 8 | b[1]
        elif 0xE000 <= u < 0xE758:
            fallback[u] = full[u]

    def reach(u):
        return 0x80 < u <= 0xFFFF and not 0xFF61 <= u <= 0xFF9F and not 0xF8F0 <= u <= 0xF8F3

    return decs, layer(inverse(decs), full, fallback, reach)


def sjis2004_code(b):
    """The JIS X 0213 code of a Shift_JIS-2004 pair, with 0x8000 on plane 2."""
    c1 = b[0] - 0x81 if b[0] < 0xE0 else b[0] - 0xC1
    c2 = b[1] - 0x40 if b[1] < 0x80 else b[1] - 0x41
    c1 = 2 * c1 + (0 if c2 < 0x5E else 1)
    c2 = (c2 if c2 < 0x5E else c2 - 0x5E) + 0x21
    if c1 < 0x5E:
        return (c1 + 0x21) << 8 | c2
    if c1 >= 0x67:
        c1 += 0x07
    elif c1 >= 0x63 or c1 == 0x5F:
        c1 -= 0x37
    else:
        c1 -= 0x3D
    return 0x8000 | c1 << 8 | c2


def jisx0213_code(u):
    """The code JIS X 0213's encoder gives `u` alone, or None."""
    s = chr(u)
    if u in (0xA5, 0x203E) or 0xFF61 <= u <= 0xFF9F:
        b = enc("iso2022_jp_2004", s)
        if b is None:
            return None
        assert b.startswith(b"\x1b$(Q") or b.startswith(b"\x1b$(P"), (hex(u), b)
        flag = 0x8000 if b[3] == 0x50 else 0
        return flag | b[4] << 8 | b[5]
    b = enc("shift_jis_2004", s)
    if b is None:
        return None
    assert len(b) == 2
    return sjis2004_code(b)


def multic(u):
    e = codecs.getincrementalencoder("shift_jis_2004")("ignore")
    return e.encode(chr(u)) == b"" and e.encode("", True) != b""


def jisx0213_tables(jisx0208, common):
    plane1 = grid_probe("iso2022_jp_2004", b"\x1b$(Q")
    plane2 = grid_probe("iso2022_jp_2004", b"\x1b$(P")
    x1 = {k: ord(v) for k, v in plane1.items() if len(v) == 1 and k not in jisx0208}
    x2 = {k: ord(v) for k, v in plane2.items() if len(v) == 1}
    assert all(len(v) == 1 for v in plane2.values())
    pairs = {k: v for k, v in plane1.items() if len(v) == 2}
    full = {}
    fallback = {u: c for u, c in common.items() if c < 0x8000}
    bodies = []
    # Shift_JIS-2004 encodes U+005C and U+007E through JIS X 0213.
    for u in [0x5C, 0x7E] + bmp():
        if multic(u):
            bodies.append(u)
            full[u] = MULTIC
            continue
        code = jisx0213_code(u)
        if code is not None:
            full[u] = code
    bmp1 = {k: v for k, v in x1.items() if v < 0x10000}
    bmp2 = {k: v for k, v in x2.items() if v < 0x10000}
    bmp_base = inverse(bmp2, 0x8000, inverse(bmp1))
    emp = {}
    for u in range(0x20000, 0x30000):
        b = enc("shift_jis_2004", chr(u))
        if b is not None:
            emp[u] = sjis2004_code(b)
    emp1 = {k: v for k, v in x1.items() if v >= 0x10000}
    emp2 = {k: v for k, v in x2.items() if v >= 0x10000}
    emp_base = inverse(emp2, 0x8000, inverse(emp1))
    pair_list = pair_encodings(bodies, pairs)
    return x1, x2, pair_list, layer(bmp_base, full, fallback), diff(emp_base, emp)


def pair_encodings(bodies, pairs):
    """The flat list of pairs: code, first and second character, with 0 for a lone first."""
    seen = {(ord(v[0]), ord(v[1])): k for k, v in pairs.items()}
    out = []
    for body in bodies:
        e = codecs.getincrementalencoder("shift_jis_2004")()
        lone = sjis2004_code(e.encode(chr(body), True))
        out.append((lone, body, 0))
        for m in range(1, 0x10000):
            if 0xD800 <= m < 0xE000:
                continue
            b = enc("shift_jis_2004", chr(body) + chr(m))
            if b is not None and len(b) == 2:
                code = sjis2004_code(b)
                out.append((code, body, m))
                assert seen.get((body, m)) == code
    assert len(seen) == len(out) - len(bodies)
    for code, v in sorted(pairs.items()):
        assert (code, ord(v[0]), ord(v[1])) in out
    flat = []
    for code, body, m in sorted(out):
        flat += [code, body, m]
    return flat


def gb_tables():
    gb2312 = {k: ord(v) for k, v in grid_probe("gb2312", b"", add=0x80).items()}
    gbkext = {}
    for c1 in range(0x81, 0xFF):
        for c2 in range(0x40, 0xFF):
            code = c1 << 8 | c2
            if code in (0xA1AA, 0xA844, 0xA1A4):
                continue
            if c1 >= 0xA1 and c2 >= 0xA1 and (code & 0x7F7F) in gb2312:
                continue
            u = one(dec("gbk", bytes([c1, c2])))
            if u is not None:
                gbkext[code] = u
    common = {}
    for u in bmp():
        b = enc("gb2312", chr(u))
        if b is not None:
            common[u] = (b[0] << 8 | b[1]) & 0x7F7F
        elif u not in (0x2014, 0x2015, 0xB7):
            b = enc("gbk", chr(u))
            if b is not None:
                common[u] = b[0] << 8 | b[1]
    base = inverse(gbkext, 0, inverse(gb2312))
    return gb2312, gbkext, diff(base, common)


def gbk_decode(c1, c2, gb2312, gbkext):
    code = c1 << 8 | c2
    special = {0xA1AA: 0x2014, 0xA844: 0x2015, 0xA1A4: 0xB7}
    if code in special:
        return special[code]
    if c1 >= 0xA1 and c2 >= 0xA1 and (code & 0x7F7F) in gb2312:
        return gb2312[code & 0x7F7F]
    return gbkext.get(code)


def gb18030_tables(gb2312, gbkext):
    ext = {}
    for c1 in range(0x81, 0xFF):
        for c2 in range(0x40, 0xFF):
            if gbk_decode(c1, c2, gb2312, gbkext) is not None:
                continue
            u = one(dec("gb18030", bytes([c1, c2])))
            if u is not None:
                ext[c1 << 8 | c2] = u
    full = {}
    gbk = set()
    for u in bmp():
        if enc("gbk", chr(u)) is not None:
            gbk.add(u)
        b = enc("gb18030", chr(u))
        if b is not None and len(b) == 2:
            full[u] = b[0] << 8 | b[1]
    ranges = []
    prev = None
    for lseq in range(39420):
        c4 = lseq % 10
        c3 = lseq // 10 % 126
        c2 = lseq // 1260 % 10
        c1 = lseq // 12600
        u = ord(dec("gb18030", bytes([c1 + 0x81, c2 + 0x30, c3 + 0x81, c4 + 0x30])))
        if prev is None or u != prev + 1:
            assert prev is None or u > prev
            ranges += [u, lseq]
        prev = u
    return ext, layer(inverse(ext), full, {}, lambda u: u not in gbk), ranges


def kr_tables():
    ksx1001 = {k: ord(v) for k, v in grid_probe("iso2022_kr", b"\x1b$)C\x0e", b"\x0f").items()}
    ext = {}
    for c1 in range(0x81, 0xFF):
        for c2 in range(0x41, 0xFF):
            if c1 >= 0xA1 and c2 >= 0xA1 and (c1 << 8 | c2) & 0x7F7F in ksx1001:
                continue
            u = one(dec("cp949", bytes([c1, c2])))
            if u is not None:
                ext[c1 << 8 | c2] = u
    want = {}
    for u in bmp():
        b = enc("cp949", chr(u))
        if b is None or len(b) != 2:
            continue
        if len(enc("euc_kr", chr(u))) == 2:
            want[u] = (b[0] << 8 | b[1]) & 0x7F7F
        else:
            want[u] = b[0] << 8 | b[1]
    base = inverse(ext, 0, inverse(ksx1001))
    return ksx1001, ext, diff(base, want)


def big5_probe(encoding, lead):
    out = {}
    for c1 in lead:
        for c2 in range(0x40, 0xFF):
            u = one(dec(encoding, bytes([c1, c2])))
            if u is not None:
                out[c1 << 8 | c2] = u
    return out


def two(encoding, u):
    b = enc(encoding, chr(u))
    if b is None or len(b) != 2:
        return None
    return b[0] << 8 | b[1]


def tw_tables():
    big5 = big5_probe("big5", range(0x81, 0xFF))
    big5_enc = {u: c for u in bmp() if (c := two("big5", u)) is not None}
    cp950 = big5_probe("cp950", range(0x81, 0xFF))
    ext = {k: v for k, v in cp950.items() if big5.get(k) != v}
    full = {u: c for u in bmp() if (c := two("cp950", u)) is not None}
    cp950_diff = layer(inverse(ext), full, big5_enc)
    return big5, diff(inverse(big5), big5_enc), ext, cp950_diff, big5_enc


def hk_tables(big5, big5_enc):
    hk = {}
    for c1 in range(0x81, 0xFF):
        for c2 in range(0x40, 0xFF):
            code = c1 << 8 | c2
            first = not 0xC6 <= c1 <= 0xC8 or (c1 < 0xC7 and c2 < 0xA1)
            if first and code in big5:
                continue
            u = one(dec("big5hkscs", bytes([c1, c2])))
            if u is not None:
                hk[code] = u
    full = {}
    for u in bmp() + list(range(0x20000, 0x30000)):
        c = two("big5hkscs", u)
        if c is not None:
            full[u] = c
    return hk, layer(inverse(hk), full, big5_enc, lambda u: u not in (0xCA, 0xEA))


def varint(out, n):
    assert n >= 0
    while n >= 0x80:
        out.append(n & 0x7F | 0x80)
        n >>= 7
    out.append(n)


def put_dec(out, table):
    varint(out, len(table))
    codes = bytearray()
    values = bytearray()
    code = 0
    u = 0
    for k in sorted(table):
        varint(codes, k - code)
        d = table[k] - u
        varint(values, d * 2 if d >= 0 else -d * 2 - 1)
        code = k
        u = table[k]
    out += codes + values


def put_enc(out, table):
    varint(out, len(table))
    u = 0
    for k in sorted(table):
        varint(out, k - u)
        varint(out, table[k])
        u = k


def put_list(out, items):
    varint(out, len(items))
    for n in items:
        varint(out, n)


def section(parts):
    out = bytearray()
    for kind, table in parts:
        {"dec": put_dec, "enc": put_enc, "list": put_list}[kind](out, table)
    return zlib.compress(bytes(out), 9)


def main():
    jisx0208, jisx0212, common, common_diff = jis_tables()
    cp932_dec, cp932_diff = cp932_tables(jisx0208, common)
    x1, x2, pairs, x_bmp, x_emp = jisx0213_tables(jisx0208, common)
    gb2312, gbkext, gb_diff = gb_tables()
    gb18030_dec, gb18030_diff, ranges = gb18030_tables(gb2312, gbkext)
    ksx1001, cp949ext, cp949_diff = kr_tables()
    big5, big5_diff, cp950_dec, cp950_diff, big5_enc = tw_tables()
    hk, hk_diff = hk_tables(big5, big5_enc)
    sections = [
        section([("dec", jisx0208), ("dec", jisx0212), ("enc", common_diff)]),
        section([("dec", cp932_dec), ("enc", cp932_diff)]),
        section([("dec", x1), ("dec", x2), ("list", pairs), ("enc", x_bmp), ("enc", x_emp)]),
        section([("dec", gb2312), ("dec", gbkext), ("enc", gb_diff)]),
        section([("dec", gb18030_dec), ("enc", gb18030_diff), ("list", ranges)]),
        section([("dec", ksx1001), ("dec", cp949ext), ("enc", cp949_diff)]),
        section([("dec", big5), ("enc", big5_diff), ("dec", cp950_dec), ("enc", cp950_diff)]),
        section([("dec", hk), ("enc", hk_diff)]),
    ]
    blob = bytearray(b"cjk1")
    blob.append(len(sections))
    end = 5 + 4 * len(sections)
    for s in sections:
        end += len(s)
        blob += end.to_bytes(4, "little")
    for s in sections:
        blob += s
    with open("src/python/cjk.bin", "wb") as f:
        f.write(blob)
    sizes = " ".join(str(len(s)) for s in sections)
    print("src/python/cjk.bin: %d bytes (sections %s)" % (len(blob), sizes))


if __name__ == "__main__":
    main()
