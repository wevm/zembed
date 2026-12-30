def a(x):
    return b(x) + 1
def b(x):
    y = [1, 2]
    return y[x]
try:
    a(0)
    a(5)
except IndexError as e:
    raise TypeError('outer') from e
