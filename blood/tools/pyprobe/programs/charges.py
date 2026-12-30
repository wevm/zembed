# Natives that pass over text, bytes, ints and items without allocating, on both sides of the size
# from which a pass costs more than its instruction.
for n in (4095, 4096):
    s = 'a' * n
    q = 'a' * (n - 1) + 'b'
    b = bytes(n)
    w = 'aé€😀' * (n // 10)
    print(s == q, s < q, s.find('b'), q.rfind('a'), q.count('b'), 'b' in s, s.isalpha(), s.islower(), s.isascii())
    print(s.split('b') == [s], q.partition('b')[1:], len(s.strip('a')), s.replace('b', 'c') is s, q.endswith(q))
    print(b.find(1), b.count(1), 1 in b, b == bytes(n), hash(b) == hash(bytes(n)), len(q.strip('ba' * 40)))
    print(w[::-1][:4], w[::7][:4], w[-2:1:-3][-4:], w[-5], w.find('b', 3, -3), len(w[::-1]) == len(w))
import sys
def traced(n):
    return 'x' * n + 'y' * n
sys.settrace(lambda *a: None)
print(len(traced(5000)))
sys.settrace(None)
