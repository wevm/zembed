# Syntax trees out of the parser and back through the compiler.
import ast
import zlib

SOURCE = '''
import os.path as p, sys
from . import a as b
@dec(1, *xs, k=2, **kw)
class C[T: int, *Ts, **P](Base, metaclass=M):
    """doc"""
    x: int = 3
    async def f(self, a, /, b: str = "s", *args, c, d=4, **kw) -> None:
        async for i in g():
            await i
        async with h() as z, w: yield
        return [j async for j in z if j if not j]
def g(n):
    global q
    total = 0
    for i in range(n):
        if i % 2 == 0: continue
        elif i > 7: break
        total += i ** 2 // 3
    else: total = -1
    while total > 100 and not n or n is None: total -= 1
    try: assert n, "message"
    except (ValueError, TypeError) as e: raise RuntimeError(f"bad {n!r:>{total}} {{}}") from e
    except* OSError: pass
    finally: del total
type A[T] = list[T]
match v:
    case {"a": 1, **rest} | [1, *_, 2]: pass
    case Point(x=0, y=(1 | 2) as k) if k: pass
    case -1 | 2+3j | None | "s": pass
    case _: pass
lambda *a, k=1: (yield)
a[1:2, ::3, ...] = {1: 2, **d}, {1, 2}, b"x\\xff", 1.5, 10**30, True, u"u"
(y := 5), x if y else z, a < b <= c != d is not e not in f, ~a @ b << 2
t"tpl {x=} {y!s:3}"
with (open(a) as f, open(b)): ok = 1
'''


def show(tree):
    print(ast.dump(tree), zlib.crc32(ast.dump(tree, include_attributes=True).encode()))


for part in SOURCE.replace("    except* OSError: pass\n", ""), "try: x\nexcept* OSError: pass\n":
    show(ast.parse(part))
for mode, text in ("eval", "a + b * c"), ("single", "x = 1; y"), ("func_type", "(int, list[str]) -> bool"):
    show(ast.parse(text, mode=mode))
for bad in "a +", "x = (1", "def f(:\n", "\0", "f'{'", "match x:\n case a|b: pass", "1 = x":
    try:
        print(ast.parse(bad))
    except (SyntaxError, ValueError) as e:
        print(type(e).__name__, e.args)

RUN = '''
def fact(n: int) -> int: return 1 if n < 2 else n * fact(n - 1)
class P:
    __match_args__ = ("x",)
    def __init__(self, x): self.x = x
def kind(v):
    match v:
        case P(x=[1, *rest]): return rest
        case {"k": k, **others}: return k, others
        case str() | bytes() as s: return s
        case _: return None
out = [fact(20), kind(P([1, 2, 3])), kind({"k": 1, "z": 2}), kind(b"b"), f"{fact(3):>5}|{'a'!r}", {i: i * i for i in range(4)}]
'''


class Doubler(ast.NodeTransformer):
    def visit_Constant(self, node):
        return ast.copy_location(ast.Constant(node.value * 2), node) if type(node.value) is int else node


for change in ast.NodeTransformer(), Doubler():
    space = {}
    exec(compile(change.visit(ast.parse(RUN)), "made.py", "exec"), space)
    print(space["out"])
six = ast.BinOp(ast.Constant(6), ast.Mult(), ast.Constant(7))
print(eval(compile(ast.Expression(ast.fix_missing_locations(six)), "made.py", "eval")))
for bad in (
    ast.Expression(ast.Name("None", ast.Load())), ast.Expression(ast.Constant([1])), ast.Expression(ast.Name("x", ast.Store())),
    ast.Module([ast.Return()], []), ast.Expression(ast.Tuple([None], ast.Load())), ast.Module([ast.Expr(1)], []),
):
    try:
        print(compile(ast.fix_missing_locations(bad), "bad.py", "eval" if type(bad) is ast.Expression else "exec"))
    except Exception as e:
        print(type(e).__name__, e)
