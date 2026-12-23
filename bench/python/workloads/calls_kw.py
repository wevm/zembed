def f(a, b=2, *args, c=3, **kw):
    return a + b + c + len(args) + len(kw)
t = 0
for i in range(300000):
    t += f(i, c=1) + f(i, 1, 2, 3, d=4)
print(t)
