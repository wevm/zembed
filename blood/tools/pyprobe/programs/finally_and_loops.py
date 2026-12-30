def f():
    for i in range(3):
        for j in range(3):
            try:
                if j == 1: break
                if i == 2: return i, j
            finally:
                print(i, j)
print(f())
x = [i for i in range(300)]
print(len(x), x[-1], len([y for y in x if y % 7 == 0]))
t = ()
for i in range(200): t += (i,)
print(len(t))
s = ''
for i in range(500): s += 'ab'
print(len(s), s[-3:])
