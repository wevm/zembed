import gc
N = gc._native
import bisect
import gc
import heapq
import math
import random
import weakref


def say(f, *a):
    try:
        print(f(*a))
    except Exception as e:
        print(type(e).__name__, e)


for x in (0.0, -0.0, 0.5, 1.0, -1.5, 3.7, 170.5, 172.0, -1e-9, 1e300, 5e-324, math.inf, -math.inf, math.nan):
    for op in range(26):
        say(N.math1, op, x)
    for y in (-2.0, 0.3, math.inf):
        for op in range(7):
            say(N.math2, op, x, y)
say(math.fma, 0.1, 10.0, -1.0)
say(math.fma, 1e300, 1e300, 0.0)
say(math.hypot, 3e200, 4e200, 1.0)
say(math.fsum, [1e100, 1.0, -1e100, 1e-3] * 3)
say(math.fsum, [math.inf, -math.inf])
say(N.math1, 99, 1.0)
r = random.Random(12345)
print(r.random(), r.getrandbits(100), r.randrange(10 ** 30), r.sample(range(50), 5), r.gauss(0, 1))
state = r.getstate()
print(r.random(), r.setstate(state), r.random())
items = [5, 3, 9, 1, 7, 7.5, 2]
heapq.heapify(items)
print(items, heapq.heappushpop(items, 4), heapq.heapreplace(items, 6), [heapq.heappop(items) for _ in range(7)])
rows = ["a", "b", "b", "d"]
print(bisect.bisect(rows, "b"), bisect.bisect_left(rows, "b"), max(rows), min((2, 1.5)), max([(1, "a"), (1, "b")]))
say(max, [1, "a"])


class Node:
    pass


n = Node()
n.me = n
w = weakref.ref(n, lambda _: print("gone"))
print(w() is n)
del n
print(gc.collect(), w())
