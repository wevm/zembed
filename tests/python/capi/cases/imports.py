# Extensions import through importlib once it loads, and the datetime C API capsule.
import importlib
import importlib.util
import sys

t = importlib.import_module("_capi_test")
print(t.version(), t.__name__, sys.modules["_capi_test"] is t)
print(importlib.util.find_spec("_capi_test").name)
import _capi_test
print(_capi_test is t, _capi_test.ANSWER)
# The datetime module's C API capsule.
for value in t.datetime_api(3):
    print(repr(value))
print(t.datetime_api(__import__("datetime").date(2000, 1, 1))[-1])
