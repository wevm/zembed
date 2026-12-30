# A call that makes an instance of 4096 bytes or more charges for it, also when a collection runs it
# again.
class R: __slots__ = ['r%d' % i for i in range(256)]
class S(R):
    __slots__ = ['s%d' % i for i in range(256)]
    def __init__(self, x): self.s0 = x
for i in range(2000): x = S(i)
print(x.s0)
