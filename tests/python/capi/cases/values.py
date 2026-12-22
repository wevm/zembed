# Ints, floats, strings, bytes, tuples, lists and dicts in both directions.
import _capi_test as t

for v in [True, False, 5, -12, 1 << 70, -(1 << 70), 2.5, "plain", "h\u00e9llo \u4e16\U0001f600", b"by", (1, 2), (), {"a": 1, "b": 2}, None]:
    print(t.describe(v))
items = [1]
print(t.describe(items), items)
print(t.make_containers())
print(t.big_numbers(1 << 70))
print(t.big_numbers(-5))
print(t.big_numbers(255))
# A dict that lives only in its owner, filled through the pointer the owner lends.
owner = {}
print(t.registry(owner), sorted(owner["registry"]))
print(t.registry(vars(t)), sorted(t.registry))
print(t.kept_default({}))
# The method definitions behind a module function and a method, read from their structs.
print(t.method_def(t.method_def), t.method_def(t.Counter.incr), t.method_def(t.Counter))
# A module function names its module, and Python code may rename it.
print(t.method_def.__module__)
t.method_def.__module__ = "_capi_test.renamed"
print(t.method_def.__module__)
# The definitions behind a getset and a member, read from their descriptors' structs.
print(t.method_def(t.Counter.__dict__["doubled"]), t.method_def(t.Point.__dict__["x"]))
print(t.method_def(t.Counter.__dict__["__add__"]), t.method_def(t.Counter.__dict__["__len__"]))
# The thread state names the main interpreter.
print(t.main_interpreter())
