t = 0
i = 0
while i < 3000000:
    t += i * 3 % 7
    i += 1
print(t)
