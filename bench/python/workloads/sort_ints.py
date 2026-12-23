a = [(i * 2654435761) % 1000003 for i in range(400000)]
b = sorted(a)
a.sort(reverse=True)
print(b[0], b[-1], b[200000], a[0])
