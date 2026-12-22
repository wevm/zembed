# Callbacks that allocate enough to force collections, and objects C holds across them.
import gc
import _capi_test as t


def churn(i):
    junk = [[j] * 50 for j in range(200)]
    return (i, len(junk), str(i) * 3)


out = t.map_calls(churn, 60)
print(len(out), out[0], out[59])
t.hold({"kept": [1, 2, 3], "name": "held"})
for _ in range(30):
    [bytes(1000) for _ in range(100)]
gc.collect()
print(t.held())
h = t.held()
h["kept"].append(4)
print(t.held())
t.release()
print(t.held())
counters = [t.Counter(i) for i in range(200)]
t.hold(counters[7])
del counters
gc.collect()
print(t.held())
t.release()
print(t.sum_fast(*range(100)))
# C instances that own large buffers die only through their twins' finalizers, so the C
# heap's growth asks for collections, as a loop of numpy arrays does.
total = 0
for i in range(400):
    blob = t.Blob(200_000)
    total += len(blob)
print(total)
# A native that calls C many times collects only after it returns, so its rerun never replays
# the items that the map already took.
sizes = list(map(len, map(t.Blob, [40_000] * 300)))
print(len(sizes), sum(sizes))
