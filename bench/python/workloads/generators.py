def gen(n):
    for i in range(n):
        if i % 3:
            yield i
def chain(n):
    yield from gen(n)
    yield from (x * 2 for x in range(n))
print(sum(chain(500000)), sum(x for x in gen(500000) if x & 1))
