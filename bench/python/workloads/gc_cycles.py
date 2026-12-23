class N:
    def __init__(self): self.other = None
t = 0
for i in range(200000):
    a = N(); b = N(); a.other = b; b.other = a
    t += 1
print(t)
