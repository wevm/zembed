class R:
    def __init__(self, n, a): self.n = n; self.a = a
rs = [R("n%d" % (i * 37 % 1000), i * 7 % 97) for i in range(100000)]
s = sorted(rs, key=lambda r: (r.a, r.n))
t = sorted([(r.n, r.a) for r in rs])
print(s[0].n, s[-1].a, t[0], t[-1])
