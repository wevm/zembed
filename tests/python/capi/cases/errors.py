# Raising exceptions in C and catching Python's exceptions in C.
import _capi_test as t

try:
    t.raise_value("bad value")
except ValueError as e:
    print("ValueError:", e)
try:
    t.raise_custom([1, 2])
except t.Error as e:
    print(type(e).__name__, type(e).__module__, isinstance(e, RuntimeError), e)
print(t.catch_call(lambda: 1 // 0))
print(t.catch_call(lambda: "fine"))
try:
    t.catch_call(lambda: {}["missing"])
except KeyError as e:
    print("KeyError passed through:", e)


def boom(x):
    raise LookupError(f"boom {x}")


try:
    t.call_with(boom, 7)
except LookupError as e:
    print("LookupError:", e)
print(t.call_with(lambda x: x * 3, "ab"))
try:
    t.map_calls(lambda i: 10 // (3 - i), 5)
except ZeroDivisionError as e:
    print("ZeroDivisionError:", e)

# A traceback through C holds the Python frames alone, and an error names a C type by its
# tp_name, as CPython's messages do.
import traceback

try:
    t.call_with(boom, 8)
except LookupError as e:
    print("frames:", [frame.name for frame in traceback.extract_tb(e.__traceback__)])


class Grumpy:
    def __add__(self, other):
        raise ArithmeticError("no adding")


try:
    t.double_it(Grumpy())
except ArithmeticError as e:
    print("frames:", [frame.name for frame in traceback.extract_tb(e.__traceback__)])
for op in (
    lambda: list(t.Table()),
    lambda: len(t.Plain()),
    lambda: t.Plain()[0],
    lambda: t.Plain() + 1,
    lambda: t.Plain().missing,
    lambda: t.Plain().__class__.__name__ + t.Plain().__class__.__qualname__,
):
    try:
        print(op())
    except (TypeError, AttributeError) as e:
        print(type(e).__name__ + ":", e)
