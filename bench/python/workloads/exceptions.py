class E(Exception): pass
t = 0
for i in range(200000):
    try:
        if i % 2:
            raise E(i)
        t += 1
    except E as e:
        t += e.args[0] % 3
    finally:
        t += 1
d = {}
for i in range(100000):
    try:
        t += d[i]
    except KeyError:
        t -= 1
print(t)
