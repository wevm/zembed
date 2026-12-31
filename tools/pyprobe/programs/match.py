class P:
    __match_args__ = ('x', 'y')
    def __init__(self, x, y): self.x = x; self.y = y
def f(v):
    match v:
        case 0 | 1: return 'small'
        case int(n) if n > 100: return 'big'
        case [a, b]: return a, b
        case [a, *rest]: return rest
        case {'k': w, **o}: return w, o
        case P(1, y=q): return q
        case P(): return 'P'
        case str() as s: return s
        case None: return 'none'
        case _: return 'other'
for v in (0, 500, [1, 2], [1, 2, 3], {'k': 4, 'z': 5}, P(1, 7), P(2, 7), 's', None, 2.5): print(f(v))
