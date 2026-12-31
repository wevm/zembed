p = property(lambda self: 1, lambda self, v: None, lambda self: None)
for name in "__get__", "__set__", "__delete__", "getter", "setter", "deleter":
    for args in (), (1,), (1, 2), (1, 2, 3):
        try:
            print(name, len(args), type(getattr(p, name)(*args)).__name__)
        except TypeError as e:
            print(name, len(args), e)
for q in property(), property(None, None, None, 'd'):
    for name, args in ("__get__", (1,)), ("__set__", (1, 2)), ("__set__", (1,)), ("__delete__", (1,)), ("__delete__", ()):
        try:
            print(name, getattr(q, name)(*args))
        except (AttributeError, TypeError) as e:
            print(name, type(e).__name__, e)

n = 10 ** 18
for a in -1, 0, 1, True, False:
    print(a ** (n + 1), a ** n, a ** 0, a ** 1, a ** (n ** 2), a ** (n ** 2 + 1), pow(a, n, 7), n.__rpow__(a))
print(2 ** 62, (-2) ** 62, 2 ** 63, (-2) ** 63, 3 ** 40, -3 ** 39)
print(b"" * n, bytearray() * n, "" * n, () * n, [] * n, b"ab" * 0, b"ab" * -3, bytearray(b"ab") * 2, b"ab" * 3)
x = bytearray(b"ab") * 0
x += b"c"
print(x, bytearray(b"ab") * 0 is x)

for base in 2, 3, 4, 8, 10, 16, 32, 36:
    top = "0123456789abcdefghijklmnopqrstuvwxyz"[base - 1]
    for k in 1, 13, 64, 150:
        assert int(top * k, base) == base ** k - 1 and int("-1" + "0" * k, base) == -base ** k
        assert int("_".join(top * k), base) == base ** k - 1
print(int("f1_e0" + "9a" * 40, 16), int("vutsr0123456789", 32), int("-0o7654321076543210765432107", 0), int("1" * 70, 2))
print(hex(int("9a" * 600, 16))[-9:], int("z" * 400, 36) % 1000007, int("0" * 500, 2), int("+0B_1", 0), int(" 0x_f ", 16))
for s, base in ("1__0", 16), ("_1", 2), ("1_", 8), ("0x", 16), ("2", 2), ("", 4), ("g", 16):
    try:
        print(int(s, base))
    except ValueError as e:
        print(e)
