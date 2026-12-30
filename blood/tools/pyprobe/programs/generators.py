def g(n):
    try:
        for i in range(n):
            got = yield i
            if got: print('got', got)
    finally:
        print('closed')
    return 'end'
def d():
    r = yield from g(2)
    print(r)
    yield 9
for v in d(): print(v)
h = g(5)
a, b, *c = g(5)
print(a, b, c, next(h), next(h))
print([x * y for x in range(3) for y in range(3) if x != y], {k: k + 1 for k in range(3)}, {x % 2 for x in range(5)})
print(sum(x for x in range(10)) if 'sum' == 1 else 0)
