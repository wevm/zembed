from collections import deque
class Task:
    def __init__(self, tid, pri): self.tid = tid; self.pri = pri; self.count = 0
    def run(self, q):
        self.count += 1
        if self.count % 5 == 0 and q:
            return q.popleft()
        return self
tasks = [Task(i, i % 4) for i in range(50)]
q = deque(tasks)
cur = tasks[0]
for i in range(300000):
    nxt = cur.run(q)
    if nxt is not cur:
        q.append(cur)
    cur = nxt
print(sum(t.count for t in tasks), cur.tid)
