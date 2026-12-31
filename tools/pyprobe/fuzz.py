"""Runs drawn inputs of the `fuzz-python` targets on the Zig and the Blood Python and compares them.

fuzz.py ZIG BLOOD compile|run|lzma COUNT FIRST LAST    from the repository's root

ZIG is `pyprobe`, which `tools/reference.sh` builds, and BLOOD is `blood/apps/py_probe`. Each seed from FIRST to
LAST draws COUNT inputs. The first are the target's corpus in tests/python/fuzz as it stands, and
the rest cut, splice, reorder and corrupt its entries. `compile` compares the code or the error.
`run` and `lzma` compare status, output, fuel and heap, under the limits below.
"""
import os, random, re, struct, subprocess, sys, tempfile

CORPUS = "tests/python/fuzz"
MEMORY, FUEL = 8 << 20, 2_000_000
MAX_BYTES = 8192
# Decodes the bytes in `data` whole and in two pieces, which must agree.
LZMA_PROGRAM = """import lzma
mode, opts, stream = data[0] & 3, data[1], data[2:]
lc = opts % 5
lzma1 = {'id': lzma.FILTER_LZMA1, 'dict_size': 4096, 'lc': lc, 'lp': opts // 5 % (5 - lc), 'pb': opts // 25 % 5}
lzma2 = {'id': lzma.FILTER_LZMA2, 'dict_size': 4096}
def decoder():
    if mode == 0: return lzma.LZMADecompressor(lzma.FORMAT_XZ)
    if mode == 1: return lzma.LZMADecompressor(lzma.FORMAT_ALONE)
    return lzma.LZMADecompressor(lzma.FORMAT_RAW, filters=[lzma1 if mode == 2 else lzma2])
def decode(*pieces):
    d, out = decoder(), b''
    try:
        for piece in pieces:
            if not d.eof: out += d.decompress(piece)
    except lzma.LZMAError: return 'bad', out
    except MemoryError: raise SystemExit(0)
    return d.eof, out
whole = decode(stream)
cut = len(stream) // 2
pieces = decode(stream[:cut], stream[cut:])
assert whole[0] == pieces[0], (whole[0], pieces[0])
assert whole == pieces or whole[0] == 'bad', (len(whole[1]), len(pieces[1]))"""
WORDS = re.compile(rb"\w+|\s+|[^\w\s]")
TOKENS = rb"""def class if elif else for while try except finally with as import from return yield await
async lambda match case type pass break continue raise global nonlocal del assert in is not and or
None True False print len range x y self * ** ( ) [ ] { } , : ; = == := -> . ... @ + - / // % << >>
& | ^ ~ < > <= >= != += \ ' " ''' f' f" t' rb' b' u' f'{ }' !r 0 1 0x 1_ 1e 1j 10**9 _ __class__
super() object int str list dict set exec( eval( compile( sorted( map( zip( iter( next( type(
isinstance( getattr( setattr( __init__ __eq__ __del__ __hash__ {x:y} (x,) *x **x""".split() + [
    b'"""', b"[x for x in]", b"#", b"\n", b"\n\t", b"\n    ", b"\t", b"\r", b"\r\n", b"\x0c", b"\x00",
    b"\xc3\xa9", b"\xff", b"\xf0\x9f\x98\x80", b"\xe2\x82\xac"]


def entries(name):
    with open(f"{CORPUS}/{name}.txt", "rb") as f:
        return f.read().split(b"\n%%\n")


def change(draw, corpus, data, binary):
    """One change to `data`, which keeps the bytes of a binary input rather than its words."""
    kind = draw.choice(["cut", "flip", "splice", "insert"] if binary else
                       ["words", "lines", "cut", "flip", "splice", "borrow", "swap", "tokens", "insert"])
    at = draw.randrange(len(data) + 1)
    if kind == "cut":
        return data[:at] + data[at + draw.randrange(1, 9):]
    if kind == "flip":
        return data[:at] + bytes([data[at] ^ 1 << draw.randrange(8)]) + data[at + 1:] if at < len(data) else data
    if kind == "splice":
        other = draw.choice(corpus)
        return data[:at] + other[draw.randrange(len(other) + 1):]
    if kind == "insert":
        return data[:at] + draw.randbytes(draw.randrange(1, 5)) + data[at:]
    if kind == "swap":
        return data.replace(draw.choice(TOKENS), draw.choice(TOKENS), 1)
    if kind == "tokens":
        return b"".join(draw.choice(TOKENS) + draw.choice((b" ", b"")) for _ in range(draw.randrange(1, 30)))
    if kind == "lines":
        lines = data.split(b"\n")
        line = lines.pop(draw.randrange(len(lines)))
        lines.insert(draw.randrange(len(lines) + 1), line * draw.choice((0, 1, 1, 1, 2)))
        return b"\n".join(lines)
    words = WORDS.findall(data)
    at = draw.randrange(len(words) + 1)
    if kind == "borrow":
        words[at:at + 1] = [draw.choice(WORDS.findall(draw.choice(corpus)) or [b""])]
    else:
        words[at:at + draw.randrange(3)] = [draw.choice(TOKENS) for _ in range(draw.randrange(1, 4))]
    return b"".join(words)


def drawn(kind, count, seed):
    """The sources of one seed."""
    draw = random.Random(f"{kind}{seed}")
    if kind == "lzma":
        corpus = [bytes.fromhex(b"".join(entry.split(b"\n")[1:]).decode()) for entry in entries(kind)]
    else:
        corpus = entries(kind) + entries("run" if kind == "compile" else "compile")
    for i in range(count):
        data = corpus[i] if i < len(corpus) else draw.choice(corpus)
        if i >= len(corpus):
            for _ in range(draw.choice((1, 1, 2, 3, 6))):
                data = change(draw, corpus, data, kind == "lzma")
        data = data[:MAX_BYTES]
        yield decoding(data) if kind == "lzma" else data


def decoding(data):
    """The program of the `lzma` target over `data`, which needs two bytes."""
    return "\n".join([f"data = bytes.fromhex('{data.ljust(2, bytes(1)).hex()}')", LZMA_PROGRAM,
                      "print(whole, pieces[0], len(pieces[1]))", ""]).encode()


def answers(program, args):
    """Each record of a probe's run. A program that stops the probe is a record of its own."""
    records, start = {}, 0
    while True:
        done = subprocess.run([program, args[0], args[1], str(start), *args[2:]], capture_output=True)
        parts = re.split(rb"(?m)^# (\d+)\n", done.stdout)
        records.update(zip(map(int, parts[1::2]), parts[2::2]))
        if done.returncode == 0:
            return records
        if not records:
            sys.exit(f"{program} failed: {done.stderr[-400:]!r}")
        start = max(records) + 1
        records[start - 1] = b"stopped: " + done.stderr[:200]


def main():
    zig, blood, kind, count, first, last = sys.argv[1:]
    mode = ["compile"] if kind == "compile" else ["run"]
    limits = [] if kind == "compile" else [str(MEMORY), str(FUEL), str(FUEL + 1)]
    total = differ = 0
    for seed in range(int(first), int(last) + 1):
        with tempfile.NamedTemporaryFile(suffix=".pack") as pack:
            for source in drawn(kind, int(count), seed):
                pack.write(b"m" + struct.pack("<I", len(source)) + source)
            pack.flush()
            a, b = (answers(program, [*mode, pack.name, *limits]) for program in (zig, blood))
        wrong = [k for k in a if a[k] != b.get(k) or a[k].startswith(b"stopped")]
        for k in wrong[:4]:
            print(f"seed {seed} input {k}: {a[k][:200]!r}\n  blood {b.get(k, b'')[:200]!r}")
        total, differ = total + len(a), differ + len(wrong)
        print(f"{kind} seed {seed}: {total} inputs, {differ} differ", flush=True)
    sys.exit(differ != 0)


if __name__ == "__main__":
    main()
