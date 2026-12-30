# Natives that pass over items without allocating, on both sides of 512 and 1,024 items, and a
# collection that the program asks for.
import gc
for n in (511, 1200):
    l = list(range(n))
    k = l[:]
    t = tuple(l)
    print(-1 in l, l.index(n - 1), l.count(5), l == k, l < k, t == tuple(l), hash(t) == hash(tuple(k)))
    l.insert(0, l.pop())
    l.remove(n - 1)
    k.pop(0)
    d = dict.fromkeys(l)
    x = set(l)
    y = set(k)
    print(l == k, d == dict(d), x <= y, x.isdisjoint({-1}), hash(frozenset(x)) == hash(frozenset(y)))
print(gc.collect() >= 0)
