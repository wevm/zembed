class P:
    def __init__(self, x, y):
        self.x = x; self.y = y
    def add(self, o):
        return P(self.x + o.x, self.y + o.y)
    def norm(self):
        return self.x * self.x + self.y * self.y
p = P(0, 0); d = P(1, 2)
t = 0
for i in range(300000):
    p = p.add(d)
    t += p.norm() % 7
print(t, p.x, p.y)
