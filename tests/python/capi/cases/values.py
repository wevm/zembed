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
