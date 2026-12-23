parts = []
for i in range(300000):
    parts.append(str(i))
s = ",".join(parts)
print(len(s), s.count("9"), len(s.split(",")))
