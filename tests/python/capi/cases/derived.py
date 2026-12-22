# Number parsing, hashes, errno errors, context variables and constructors of guest types.
import sys
import _capi_test as t

for text, base in [("42", 10), ("  -0x1F rest", 0), ("0b101", 0), ("0o17", 8), ("012", 0),
                   ("0", 0), ("0x", 16), ("0x", 0), ("000", 0), ("0012", 0), ("0b2", 2), ("zz", 36), ("", 10), ("+7", 10), ("abc", 10),
                   ("99999999999999999999", 10), ("-9223372036854775808", 10),
                   ("9223372036854775808", 10), ("ff", 16), ("7", 1)]:
    print(repr(text), base, t.parse_int(text, base))
for whole in (True, False):
    for text in ["1.5", "-2e3", "inf", "-Infinity", "nan", "1.5x", "0x10", "-0X1", " 1", "",
                 "1e400", "-1e400", "1e-400"]:
        try:
            print(repr(text), t.parse_float(text, whole))
        except (ValueError, OverflowError) as e:
            print(repr(text), type(e).__name__, e)

class Complexish:
    def __complex__(self):
        return 3 + 4j


for value in [2 + 3j, 1.5, 7, -(10**30), 0, Complexish(), float("inf")]:
    print(t.numbers(value))
try:
    t.numbers("1+2j")
except TypeError as e:
    print("TypeError", e)
print(t.from_text("  ff ", 16), t.from_text("0b11", 0), t.from_text("1_000", 10))
try:
    t.from_text("12a", 10)
except ValueError as e:
    print("ValueError", e)
for code in [2, 13, 0]:
    try:
        t.errno_error(code)
    except OSError as e:
        print(type(e).__name__, e.errno, e.strerror)


class Point:
    def norm(self, scale):
        return scale * 5


method, alias, view = t.wrap(Point.norm, Point(), list, (int,), b"abc")
print(method(2), alias, alias.__origin__, alias.__args__, view.tolist())


class File:
    def fileno(self):
        return 9


print(t.file_descriptor(3), t.file_descriptor(File()))
for bad in [-1, "x"]:
    try:
        t.file_descriptor(bad)
    except (ValueError, TypeError) as e:
        print(type(e).__name__, e)
print(t.context_var("set"))
print(t.context_var(("a", "pair")))
for raw in (False, True):
    sys.stdout.flush()
    t.print_object("caf\u00e9", raw)
    sys.stdout.flush()
    print()
