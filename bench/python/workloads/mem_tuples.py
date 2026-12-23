rows = [(i, str(i), float(i)) for i in range(400000)]
print(len(rows), rows[-1][1], sum(r[0] for r in rows))
