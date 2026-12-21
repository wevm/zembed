# Module functions with every calling convention, PyArg_ParseTuple and Py_BuildValue.
import _capi_test as t

print(t.version())
print(t.double_it(21), t.double_it("ab"))
print(t.add(2, 3))
print(t.greet("Ann"))
print(t.greet("Bo", "Hi", times=2))
print(t.greet(name="Cy", greeting="Hey"))
print(t.sum_fast(), t.sum_fast(1, 2, 3))
print(t.kw_fast(1, 2, a=3, b="x"))
print(t.build())
print(t.parse_all(3, 1.5, "s", b"yy", [1], True))
print(t.parse_all(4, 3, "t", b"", None))
print(t.ANSWER, t.NAME, t.version.__doc__)
for bad in [lambda: t.add(1), lambda: t.add("a", 2), lambda: t.greet(), lambda: t.version(1)]:
    try:
        bad()
    except TypeError as e:
        print("TypeError:", e)
