def A(i, j):
    return 1.0 / ((i + j) * (i + j + 1) // 2 + i + 1)
def Av(x, n):
    return [sum([A(i, j) * x[j] for j in range(n)]) for i in range(n)]
def Atv(x, n):
    return [sum([A(j, i) * x[j] for j in range(n)]) for i in range(n)]
n = 150
u = [1.0] * n
for _ in range(10):
    v = Atv(Av(u, n), n)
    u = Atv(Av(v, n), n)
vBv = sum([a * b for a, b in zip(u, v)]); vv = sum([b * b for b in v])
print(round((vBv / vv) ** 0.5, 9))
