total = 0
for i in range(10):
    if i == 3: continue
    if i == 8: break
    total += i
else:
    print('never')
n = 0
while n < 5:
    n += 1
else:
    print('done', n)
print(total, 'yes' if total else 'no', total and 7, 0 or 'x', None or 0)
assert total
