t = 0
p = (1, 2, 3)
for i in range(500000):
    a, b, c = p
    p = (b, c, a + i % 3)
    t += p[2]
print(t, hash((1, 2)) == hash((1, 2)))
