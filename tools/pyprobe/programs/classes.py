class A:
    x = 1
    def __init__(self, v): self.v = v
    def m(self): return self.v + self.x
    def __add__(self, o): return A(self.v + o.v)
    def __eq__(self, o): return self.v == o.v
    def __repr__(self): return 'A!'
class B(A):
    x = 10
    def m(self): return super().m() * 2
    @property
    def twice(self): return self.v * 2
    @staticmethod
    def s(a): return a
    @classmethod
    def c(cls): return cls.x
b = B(4)
b.w = 5
print(b.m(), b.twice, B.s(3), b.c(), b.w, isinstance(b, A), issubclass(B, A))
print((A(1) + A(2)).v, A(1) == A(1), A(1) != A(2), repr(A(1)), B.__mro__[1] is A, type(b) is B)
class S:
    __slots__ = ('p', 'q')
s = S(); s.p = 1
print(s.p, hasattr(s, 'q'), getattr(s, 'q', 9))
del b.w
print(hasattr(b, 'w'))
