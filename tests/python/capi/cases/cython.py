# The C API functions that Cython's generated modules call beyond numpy's core.
import _capi_test as t
import os
import sys

r = t.sets([1, 2, 3])
print(r[:5], sorted(r[5], key=str), sorted(r[6], key=str), type(r[5]).__name__, type(r[6]).__name__)


class Box:
    pass


print(t.weakrefs(Box()))
print(t.doubles(2.5), t.doubles(1e22), t.doubles(-0.1))
print(t.strings("banana"))
r = t.imports("os")
print(r[:3], r[3].__name__, r[4], type(r[5]).__name__, r[5].__name__, sys.modules["_capi_made"] is r[5])
try:
    raise KeyError("outer")
except KeyError:
    print(t.exc_info(ValueError("inner", 2)), sys.exc_info()[1])
print(t.exc_info(TypeError("alone")))
f, same = t.methods("receiver")
print(f(7), f.__name__, f.__module__, same)
print(t.keywords({"a": 1}))
try:
    t.keywords({1: 2})
except TypeError as e:
    print("TypeError:", e)
print(t.evaluate("6 * 7"), t.evaluate("[x * 2 for x in range(3)]"))
# A type reports the sizes of its struct, and code objects take CPython's 18 arguments.
print(t.Counter.__basicsize__ > 16, t.Counter.__itemsize__, type.__dictoffset__ > 0)
f = lambda a, b, *args, c, **kw: 0
co = f.__code__
c = type(co)(co.co_argcount, co.co_posonlyargcount, co.co_kwonlyargcount, co.co_nlocals,
             co.co_stacksize, co.co_flags, co.co_code, co.co_consts, co.co_names,
             co.co_varnames, "made.py", "made", "made", 12, b"", b"")
print(c.co_name, c.co_qualname, c.co_filename, c.co_firstlineno, c.co_argcount,
      c.co_kwonlyargcount, c.co_varnames)
# A class made in C takes its base's metaclass and the namespace its __prepare__ returns.
import enum
Level = t.make_class(enum.IntEnum)
print(type(Level).__name__, list(Level), Level.HIGH > Level.LOW, Level(5).name)
# A C error carries the traceback entry of the frame that Cython's limited API passes.
exc, tb = t.traceback_here("timezones.pyx")
print(repr(exc), tb.tb_frame.f_code.co_filename, tb.tb_next is None)
