t = 0
for i in range(200000):
    s = f"{i:05d}|{i * 1.5:.2f}|{hex(i)}|{'x' * (i % 5)}"
    t += len(s)
print(t, "%d-%s-%.3f" % (7, "a", 3.14159), "{:>8}".format("ab"))
