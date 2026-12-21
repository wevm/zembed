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
