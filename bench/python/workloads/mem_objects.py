class Node:
    def __init__(self, v, nxt): self.v = v; self.nxt = nxt
head = None
for i in range(500000):
    head = Node(i, head)
t = 0
while head is not None:
    t += head.v; head = head.nxt
print(t)
