# A static type with tp_new, methods, members, getsets and slots, and a heap type.
import _capi_test as t

c = t.Counter(3, step=2, label="c")
print(repr(c))
print(c.count, c.step, c.label, c.doubled)
print(len(c), list(c), 4 in c, 5 in c, bool(c), bool(t.Counter()))
print(c.incr(), c.incr(times=2), c.count)
c.step = 5
c.doubled = 20
print(c.count, c.step)
d = c + 5
print(type(d).__name__, d, int(d))
try:
    c.count = 1
except AttributeError as e:
    print("AttributeError")
try:
    del c.doubled
except AttributeError as e:
    print("AttributeError:", e)
c.reset()
print(c, t.Counter.from_pair((1, 2)))
print(t.Counter.__name__, t.Counter.__module__, t.Counter.__doc__, t.Counter.incr.__doc__)
print(isinstance(c, t.Counter), type(c) is t.Counter)


class Sub(t.Counter):
    def twice(self):
        return self.count * 2


s = Sub(4)
print(s.twice(), s.incr(), isinstance(s, t.Counter))
p = t.Point(3, 4)
print(p, p.norm2(), p.x, p.y, p == t.Point(3, 4), p != t.Point(3, 4), p == 1)
p.x = 6
print(p, t.Point(), t.Point(y=1), t.Point.__doc__, t.Point.__module__)
try:
    t.Point("a")
except TypeError as e:
    print("TypeError:", e)
# A dict that a getset reads through PyObject_GenericGetDict, as functools.update_wrapper does.
import functools
a = functools.update_wrapper(t.Attrs(), t.method_def)
a.extra = 1
print(a.__name__, a.__module__, a.__wrapped__ is t.method_def, sorted(a.__dict__))
# A call through PyVectorcall_Call, a type's tp_call that reads the instance's function.
caller = t.Caller()
print(caller(), caller(1, "two"), caller(3, key=4, other=5))
# A C metatype is the metaclass of its types and of their subclasses.
print(type(t.Tagged) is t.Meta, type(t.SubTagged) is t.Meta, t.Tagged.tag, t.SubTagged.tag)
# A tp_iter that returns PySeqIter_New(self) iterates by index.
print(list(t.Squares()), [v for v in t.Squares()])
# A C subclass of float made through float's tp_new holds its value on both sides.
c = t.Celsius("21.5")
print(c, float(c), c + 1, c.kelvin(), isinstance(c, float), type(c).__name__, t.Celsius())
# A static type lacks Py_TPFLAGS_HEAPTYPE in __flags__, and a type from a spec carries it.
heap = 1 << 9
print(t.Counter.__flags__ & heap, t.Point.__flags__ & heap, Sub.__flags__ & heap)
print(t.Counter.__flags__ & (1 << 8), t.Counter.__flags__ & (1 << 12))
# A type call whose __init__ makes more C calls than the bridge keeps results for, and
# collects at the end, so the call reruns: __new__ must not run again.
import gc
calls = []


def hook():
    calls.append(t.version())
    if len(calls) == 80:
        gc.collect()


p = t.Primed(hook)
print(p.primed, len(calls), type(p).__name__)
# A C descriptor's tp_descr_get receives NULL for the instance of a class access.


class Owner:
    attr = t.Described()


print(Owner.attr[0], Owner.attr[1] is Owner, Owner().attr[0])
print(t.Described().__get__(None, int)[0], t.Described().__get__(5)[0])
# A getset descriptor names its class, which its __qualname__ and __doc__ read.
d = t.Counter.__dict__["doubled"]
print(d.__objclass__.__name__, d.__qualname__, d.__doc__, repr(t.Meta.__dict__["tag"].__doc__))
# A class whose C base is not its first base still lays out the C struct, as pandas' Block
# extends its Cython base after a mixin.


class Mixin:
    def kind(self):
        return "mixed"


class Mixed(Mixin, t.Counter):
    pass


m = Mixed(7, step=3, label="m")
print(m.kind(), m.count, m.step, m.label, m.incr(2), m)


# A class makes its instances with its solid base's tp_new, though another C base's __new__
# comes first in its MRO, as pandas' MultiIndexUIntEngine does.
class Both(t.Plain, t.Counter):
    pass


both = Both(5, step=2)
print(both.count, both.step, both)
# A C type is a sequence by sq_item and a mapping by mp_subscript, as numpy's dtype, which
# has only mapping slots, reads as no sequence.
print(t.protocols(t.Table()), t.protocols(t.Squares()), t.protocols(t.Counter()))
print(t.protocols([1]), t.protocols({}), t.protocols((1,)), t.protocols("ab"), t.protocols(5))
print(t.protocols(range(2)))
# A type with mapping slots alone is not iterable, as np.tile reads a numpy scalar as one count.
try:
    tuple(t.Table())
except TypeError as e:
    print("iterate", type(e).__name__)
# A C subclass of str calls str's tp_new and keeps its own field, as numpy's str_ does.
lab = t.Label("north")
print(lab, repr(lab), type(lab).__name__, isinstance(lab, str), lab.upper(), len(lab), lab.tag())
print(lab == "north", t.describe(lab), t.Label() == "", sorted([t.Label("b"), "a"]))
# An iterator that ends with NULL and no exception leaves no C result waiting on a rerun,
# so a loop that ends many of them never fills the table of waiting C calls.
total = 0
for i in range(200):
    total += sum(t.Countdown(3))
    for v in t.Countdown(2):
        total += v
print(total, list(t.Countdown(4)), next(t.Countdown(0), "empty"))
