a = []
for i in range(500000):
    a.append(i * 7919 % 100003)
b = a[::2] + a[1::2]
b.reverse()
c = a[:]
c.insert(0, -1); c.pop(); c.pop(0)
print(sum(b), max(a), a.index(5), len(c), b[1000:1003], a.count(42))
