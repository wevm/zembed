class A:
    def v(self): return 1
    @property
    def w(self): return 2
class B(A):
    def v(self): return super().v() + 1
class C(B):
    __slots__ = ()
    def v(self): return super().v() * 2
objs = [A(), B(), C()] * 10
t = 0
for _ in range(10000):
    for o in objs:
        t += o.v() + o.w
print(t)
