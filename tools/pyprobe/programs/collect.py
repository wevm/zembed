# Garbage in cycles, a finalizer order, and tables that grow and shrink while the heap moves.
class Node:
    def __init__(self, n):
        self.n = n
        self.me = self
        self.pad = [n] * 40
kept = []
for i in range(400):
    x = Node(i)
    if i % 97 == 0:
        kept.append(x)
print([k.n for k in kept], kept[1].me is kept[1])
table = {}
for i in range(2000):
    table[i % 50, str(i % 7)] = 'v' + str(i)
print(len(table), table[3, '3'], sum([len(v) for v in table.values()]))
text = ''
for i in range(300):
    text = text + 'é' + str(i)
print(len(text), text[-5:])
big = 1
for i in range(1, 200):
    big *= i
print(big % (10 ** 9 + 7))
