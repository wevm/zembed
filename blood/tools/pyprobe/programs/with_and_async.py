class C:
    def __init__(self, n, eat=False): self.n = n; self.eat = eat
    def __enter__(self): print('in', self.n); return self
    def __exit__(self, t, v, tb): print('out', self.n, t is None); return self.eat
with C(1) as a, C(2, True):
    print(a.n)
    1 / 0
print('after')
class W:
    def __await__(self):
        r = yield 'w'
        return r
async def co(): return await W() + 1
c = co()
print(c.send(None))
try: c.send(41)
except StopIteration as e: print(e.value)
