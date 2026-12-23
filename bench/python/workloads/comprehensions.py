t = 0
for k in range(40):
    a = [i * k for i in range(20000)]
    d = {i: i * 2 for i in range(0, 20000, 3)}
    s = {i % 1000 for i in a}
    t += len(a) + len(d) + len(s) + a[-1]
print(t)
