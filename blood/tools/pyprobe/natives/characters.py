import gc
N = gc._native
import unicodedata as U


def say(f, *a):
    try:
        print(ascii(f(*a)))
    except Exception as e:
        print(type(e).__name__, ascii(str(e)))


for c in "aA1_ \0\xb2\xbd\u0301\u0660\u0e33\u1100\u2160\u2118\u3007\uac01\ud7a3\ud800\ue000\ufb01\ufdfa\U0001d7ce\U0002f868\U0010ffff\u20c0":
    print(ascii(c), U.name(c, None), U.category(c), U.bidirectional(c), U.combining(c), U.east_asian_width(c), U.mirrored(c),
          U.decomposition(c), U.decimal(c, None), U.digit(c, None), U.numeric(c, None), c.isidentifier(), ("a" + c).isidentifier())
    old = U.ucd_3_2_0
    print(old.name(c, None), old.category(c), old.numeric(c, None), ascii(old.normalize("NFKC", c)))
marks = "e\u0301\u0323 \u0323\u0301e a\u0315\u0300\u05ae\u0062 \u1100\u1161\u11a8 \uac00\u11a7 \ufdfa \u212b \u0344 \u0f73\U0001d15e\u0958"
for form in ("NFC", "NFD", "NFKC", "NFKD"):
    print(form, ascii(U.normalize(form, marks)), U.is_normalized(form, marks), U.is_normalized(form, "plain \xe9"))
for name in ("LATIN SMALL LETTER A", "latin small letter gha", "HANGUL SYLLABLE GAG", "HANGUL SYLLABLE GAGX",
             "CJK UNIFIED IDEOGRAPH-4E00", "CJK UNIFIED IDEOGRAPH-04E00", "CJK UNIFIED IDEOGRAPH-4e00", "TANGUT IDEOGRAPH-17000",
             "BEL", "LF", "KEYCAP DIGIT ONE", "NO SUCH NAME", "", "X" * 257, "DIGIT NINE", "DIGIT ONE"):
    say(N.ucd_lookup, name, True)
    say(U.lookup, name)
for a in ((), ("ab",), ("",), (1,), ("a", 1, 2), ("\0",), ("\0", 5)):
    say(U.name, *a)
    say(U.decimal, *a)
for a in (("nfc", "a"), ("NFC", 1), (1, "a"), ("NFC",)):
    say(U.normalize, *a)
say(U.category, "ab")
say(U.ucd_3_2_0.category, 1)
say(eval, r'"\N{DIGIT ONE}\N{bel}\N{hangul syllable gag}"')
say(eval, r'"\N{NOT A NAME}"')
say(eval, r'"\N{KEYCAP DIGIT ONE}"')
names = {}
exec("\ufb01x = 1; \xe9 = 2; e\u0301 += 1", names)
print(ascii(sorted(k for k in names if k[0] != "_")), names["\xe9"])
marks = '\u0301\u0316\u0345\u031b\u0327' * 40
print(ascii(U.normalize('NFC', 'e' + marks))[:40], ascii(U.normalize('NFD', marks[:31]))[-26:], len(U.normalize('NFD', '한é' * 50)))
