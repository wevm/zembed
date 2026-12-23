d = {}
for i in range(1000000):
    d[i * 7 % 200003] = i
t = 0
for i in range(1000000):
    t += d.get(i, 1)
print(len(d), t)
