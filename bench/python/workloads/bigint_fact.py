for _ in range(20):
    f = 1
    for i in range(2, 1400):
        f *= i
s = str(f)
print(len(s), s[:20], sum(int(c) for c in s[-2000:]))
