# Extensions import through importlib once it loads, and the datetime C API capsule.
import gc
import importlib
import importlib.util
import sys

# A collection now leaves the bridge's start room, so only the init's own collection moves
# cells, and the import's rerun must find the module that init made.
gc.collect()

t = importlib.import_module("_capi_test")
print(t.version(), t.__name__, sys.modules["_capi_test"] is t)
print(importlib.util.find_spec("_capi_test").name)
import _capi_test
print(_capi_test is t, _capi_test.ANSWER, sys._capi_test_inits)
# The datetime module's C API capsule.
for value in t.datetime_api(3):
    print(repr(value))
print(t.datetime_api(__import__("datetime").date(2000, 1, 1))[-1])
