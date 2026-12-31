import re

TEXT = "The rain in Spain 2024-01-02 x1y22z333 aaa\nfoo_bar É ß K\u212a \u017f aXbXc"
for pattern, flags in (
    (r"\b\w+ain\b", 0), (r"(\d+)-(\d+)-(\d+)", 0), (r"(?P<k>[a-z])(\d+)", 0), (r"^foo", re.M), (r"a{2,3}?", 0), (r"(a)|b", 0),
    (r"k", re.I), (r"s", re.I), (r"[^\W\d_]+", 0), (r"(?<=in )\w+", 0), (r"(?<!a)a", 0), (r"(\w)\1", 0), (r"(?:a|ab)*+c", 0),
    (r"(?>a+)a", 0), (r".*?X", 0), (r"(x)?(?(1)\d|\w)", 0), (r"é", re.I), (r"\Z", 0), (r"", 0), (r"(?s:.)\n(?-s:.)", 0), (r"\w", re.A),
):
    p = re.compile(pattern, flags)
    m = p.search(TEXT)
    print(ascii(pattern), m and (m.span(), m.groups(), m.lastindex), len(p.findall(TEXT)), ascii(p.sub("<\\g<0>>", TEXT, 2)), len(p.split(TEXT)))
    print(p.match(TEXT, 4), p.fullmatch("aaa"), [m.span() for m in p.finditer(TEXT)][:6])
print(re.findall(rb"[\x80-\xff]+", TEXT.encode()), re.sub(rb"a", lambda m: m[0].upper(), b"banana"))
print(re.match(r"(?:(a)|b)*", "ab").regs, re.escape("a.b"), re.compile(r"(a+)+$").match("a" * 18 + "b"))
