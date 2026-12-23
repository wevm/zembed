def make(k):
    def g(x):
        return x + k
    return g
t = 0
for i in range(300000):
    t += make(i)(1)
fs = [lambda x, i=i: x * i for i in range(100)]
for _ in range(2000):
    for f in fs:
        t += f(2)
print(t)
