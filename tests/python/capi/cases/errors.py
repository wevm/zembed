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
