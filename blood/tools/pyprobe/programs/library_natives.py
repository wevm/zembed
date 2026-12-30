# `_native` stays out of a guest's imports, and a call that reaches it through a library module's
# globals has its arguments checked.
import gc
import sys


def attempt(f, *args):
    try:
        print(f(*args))
    except Exception as e:
        print(type(e).__name__, e)


attempt(__import__, "_native")
print("_native" in sys.modules, hasattr(gc._native, "prelude"))
native = gc._native
attempt(native.class_layout)
attempt(native.class_layout, 1)
attempt(native.gen_state, len)
attempt(native.write, 3, "x")
attempt(native.box, int, "a")
attempt(native.sort, [2, 1], [1], False)
attempt(native.bytearray_splice, bytearray(b"abc"), 2, 1, b"")
attempt(native.code_make, (1, 2))


def f(a, b=2):
    return a, b


f.__defaults__ = (1, 2, 3, 4)
print(f(), f(9))
attempt(f.__code__.replace, 1)
attempt(type(f).__dict__["__code__"].fset, f)
print(type(eval((x for x in ()).gi_code, {".0": iter([])})).__name__)


def helper_globals():
    return sorted(map(lambda _: globals() is f.__globals__, [1]))


print(helper_globals())
deep = ()
for _ in range(3000):
    deep = (deep,)
attempt(hash, deep)
