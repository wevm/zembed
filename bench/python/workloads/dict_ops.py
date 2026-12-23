d = {}
for i in range(300000):
    d["k" + str(i % 50000)] = i
t = 0
for i in range(300000):
    t += d.get("k" + str(i % 70000), 0)
for k in list(d)[:1000]:
    del d[k]
print(t, len(d), sum(d.values()) % 1000003)
