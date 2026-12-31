import _codecs
import gc
N = gc._native


def say(f, *a):
    try:
        print(ascii(f(*a)))
    except Exception as e:
        print(type(e).__name__, ascii(str(e)))


HANDLERS = ("strict", "ignore", "replace", "backslashreplace", "xmlcharrefreplace", "surrogateescape", "surrogatepass", "other")
BAD = {
    0: b"a\xc3\xa9\xe2\x82\xac\xf0\x9f\x98\x80 \xff \xe2\x82x \xed\xa0\x80 \xf4\x90\x80\x80 \xc0\x80 \xf0\x9f\x98",
    1: b"ab\x80\xffc", 2: b"ab\xff",
    3: b"a\0=\xd8\0\xde=\xd8b\0\0\xdc=\xd8", 4: b"\0a\xd8=\xde\0\xd8=\0b\xdc\0\xd8",
    5: b"a\0\0\0\0\xd8\0\0\0\0\x11\0a\0", 6: b"\0\0\0a\0\0\xd8\0\0\x11\0\0\0",
    7: b"a+-+IKw-b+IKw c+2AA-+2D3eAA-x+A-+AB-+!\xff+IKwx!+2D3",
    8: rb"\x41\u20ac\ud800\U0001f600\N{DIGIT ONE}\N{nope}\777\08\q\\\n\x4\U00110000\N\u12",
    9: rb"\x41\u20ac\\u20ac\U0001f600\U00110000\u12",
}
for kind, data in BAD.items():
    for handler in HANDLERS:
        say(N.codec_decode, kind, data, handler, True, 0)
    say(N.codec_decode, kind, data, "replace", False, 1)
TEXT = "a\xe9\u0100\u20ac\ufffe\U0001f600\ud800\udc80\udcff+-/~\\\n\t\x7f\0"
for kind in range(10):
    for handler in HANDLERS:
        say(N.codec_encode, kind, TEXT, handler, 1)
for a in ((10, b"", "strict", True, 0), (-1, b"", "strict", True, 0), (0, b"", "strict", True, 1), (0, "", "strict", True, 0), (0, b"", 1, True, 0)):
    say(N.codec_decode, *a)
for name in ("utf-16", "utf_32", "UTF-8", "latin 1", "ascii", "cp1252", "utf-8-sig", "utf-7", "shift_jis", "punycode", "nope"):
    say(TEXT[:4].encode, name, "replace")
    say(b"\xff\xfea\0\0\0".decode, name, "ignore")
    say("ab".encode, name)
say("\ud800".encode)
table = "\0" + "".join(chr(i) for i in range(1, 250)) + "\u20ac\ufffea\u0100\u0101\u0102"
encoding = N.charmap_build(table)
print(len(encoding), encoding[-15:], N.charmap_build(table[1:]), N.charmap_build("a" + table[1:]))
say(N.charmap_decode, bytes(range(247, 256)), table, 0)
say(N.charmap_decode, b"abc", table[:98], 0)
say(N.charmap_encode, "a\u20ac\u0100zz\u0900\u0901b", encoding, 1)
mapping = {97: 98, 98: "xy", 99: None, 100: "\ufffe", 101: -1, 102: 1.5, 103: 0xFFFE}
for c in b"abcdefgh":
    say(N.charmap_decode, bytes([97, c, 97]), mapping, 0)
mapping = {97: 98, 98: b"xy", 99: None, 100: 256, 101: "s"}
for c in "abcdef":
    say(N.charmap_encode, "a" + c + "fa", mapping, 0)
for errors in (None, "ignore", "replace", "zz"):
    say(N.escape_decode, rb"\x41\x4\n\q\400\N\u12\
\x", errors)
say(N.escape_decode, b"a\\", None)
say(N.escape_encode, bytes(range(5, 45)) + b"\\'\x7f\xff")
say(N.escape_encode, bytearray())
print([N.normalize_encoding(n) for n in ("UTF-8", "  a  b.c ", "--", "\xe9x")])
print(len(N.cjk_data()), hash(N.cjk_data()[:4]))
