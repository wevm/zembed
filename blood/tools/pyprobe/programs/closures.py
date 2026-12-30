def outer(a):
    b = a * 2
    def inner(c):
        nonlocal b
        b += c
        return a, b, c
    return inner
f = outer(3)
print(f(1), f(10))
g = lambda x, y=2, *z, k=5, **o: (x, y, z, k, o)
print(g(1), g(1, 3, 4, 5, k=6, m=7), g(*[1, 2, 3], **{'q': 1}))
def total():
    global seen
    seen = 4
total()
print(seen)
def rec(n): return 1 if n < 2 else n * rec(n - 1)
print(rec(20))
del f
