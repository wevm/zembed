a = set(range(0, 200000, 2)); b = set(range(0, 200000, 3))
t = 0
for _ in range(20):
    t += len(a & b) + len(a | b) + len(a - b) + len(a ^ b)
print(t, 6000 in a, 6001 in b)
