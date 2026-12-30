import gc
N = gc._native
import ast
import io

for text in ("a\r\nb\rc\n\nlast", "é€\r\n😀\r", "", "\n"):
    for newline in (None, "", "\n", "\r", "\r\n"):
        print(ascii(list(io.TextIOWrapper(io.BytesIO(text.encode()), encoding="utf-8", newline=newline))), end=" ")
        f = io.TextIOWrapper(io.BytesIO(text.encode()), encoding="utf-8", newline=newline)
        try:
            print(ascii((f.readline(2), f.readline(), f.read(2), f.read())))
        except UnicodeDecodeError as e:
            print(e)
# The state that a text file over a real file keeps: its text, the byte cursor and the newline mode.
for mode in range(5):
    state = ["a\r\né\r\r\nlast", 0, mode, 0, 0, 0, 0]
    print([ascii(N.io_text_readline(state, n)) for n in (1, 2, -1, 0, -1)], N.io_text_read(state, 3), state[1:], end=" ")
    state[1], state[6] = -1, 3
    print(ascii(N.io_text_read(state, 2 ** 40)), state[1:])
b = io.BytesIO(b"abcdef")
print(b.read(2), b.write(b"XY"), b.tell(), b.seek(9), b.write(b"!"), b.getvalue(), b.seek(1), b.read())
for data in (b"abc", "é".encode(), b"\xff", b"\xed\xa0\x80", b"a" * 40 + b"\xc3"):
    print(N.io_utf8_check(data), end=" ")
print()
SOURCE = '''
import a.b as c
from . import d
@w
class C[T](B, k=1):
    x: int = 1
    async def f(self, a, /, b=2, *c, d, e=5, **g) -> None:
        async with a as b, c: await d
        return [i async for i in y if i > 1 if not i]
def g():
    global q
    try: raise X from None
    except (A, B) as e: pass
    else: del a[1:2], b.c
    finally: yield from z
match v:
    case [1, *_, {"k": s, **r}] | P(1, z=-2) if s: pass
    case None | "s" "t": pass
for i in x: continue
else: break
print(f"{a!r:>{w}} {b=}", b"x", 1_0, 2.5, 3j, ..., lambda *a, k=1: (yield), a if b else c)
x += -a ** b @ c // d and not e or f < g <= h is not i not in j
{**a, 1: 2}, {*a}, {k: v for k, v in z}, (n := 5)
'''
tree = ast.parse(SOURCE)
print(ast.dump(tree, include_attributes=True))
tree.body = tree.body[:1]
print(compile(tree, "t", "exec").co_names)
for source, mode in (("1 +", "exec"), ("a = ", "exec"), ("a b", "eval"), ("(", "exec"), ("x = 'a", "exec"), ("\0", "exec")):
    try:
        print(ast.dump(ast.parse(source, mode=mode)))
    except Exception as e:
        print(type(e).__name__, e)
for node in (ast.Constant(5), ast.BinOp(ast.Constant(2), ast.Mult(), ast.Constant(4)), ast.Name("y", ast.Store()), ast.Constant([])):
    try:
        print(eval(compile(ast.fix_missing_locations(ast.Expression(node)), "t", "eval")))
    except Exception as e:
        print(type(e).__name__, e)
