class V:
    __slots__ = ("a", "b")
    def __init__(self, a, b): self.a = a; self.b = b
    def __add__(self, o): return V(self.a + o.a, self.b + o.b)
    def __eq__(self, o): return self.a == o.a and self.b == o.b
    def __hash__(self): return hash((self.a, self.b))
    def __lt__(self, o): return (self.a, self.b) < (o.a, o.b)
s = V(0, 0)
seen = set()
for i in range(100000):
    s = s + V(i % 3, 1)
    seen.add(V(i % 50, i % 7))
print(s.a, s.b, len(seen), min(seen).a)
