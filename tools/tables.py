"""Writes the Blood tables that derive from committed data, or checks that they still do.

usage: python3 tools/tables.py [--check] [LAYOUT]

It writes the Unicode tables of JavaScript and Python, the property order of the builtins and the
engine's embedded JavaScript, and runs the generators in `blood/tools/pylib` for the tables of
Python. `--check` writes nothing, names each file that differs from its source, and exits with 1.

LAYOUT is the digest of the engine's representation in hexadecimal. A change to a layout, an opcode or
a format version needs a new one. Without it, the committed file keeps its own.

The `.bin` files of Unicode data come from `tools/unicode.zig`, which runs in the reference that
`tools/reference.sh` builds. The outputs of `pylib.py` that Git ignores stay with
`blood/tools/images.sh`.
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import textwrap

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
# The columns of the lists of names in the Unicode database of Python.
WIDTH = 110
# The generators in `blood/tools/pylib` and the committed file each one writes.
SCRIPTS = {
    "cjk.py": "blood/python/cjk/data.blood",
    "natives.py": "blood/python/natives_table.blood",
    "pylib.py": "blood/python/docs.blood",
}
# The functions of `builtins.js` that the guarded loops recognize, by the text at their start.
STARTS = [
    ("EVERY_START", b"every(f, self = undefined) {"),
    ("ITEMS_START", b"(o, len, f, skipHoles) => {"),
    ("REDUCE_START", b"reduce(f, ...init) {"),
    ("FILTER_START", b"filter(f, self = undefined) {"),
    ("MAP_START", b"map(f, self = undefined) {"),
]
LAYOUT = "blood/js/engine/layout.blood"


def read(path):
    with open(os.path.join(ROOT, path), "rb") as f:
        return f.read()


def literal(data, more={}):
    """`data` as a Blood byte string. `more` names further bytes with a short escape."""
    keep = {ord('"'): '\\"', ord("\\"): "\\\\", **more}
    return 'b"' + "".join(keep.get(b) or (chr(b) if 32 <= b < 127 else "\\x%02x" % b) for b in data) + '"'


def const(name, data, public=False):
    return f"{'pub ' if public else ''}const {name}: [u8; {len(data)}] = {literal(data)}\n"


def js_blob(path, name, what):
    """A whole file as one constant, which the package of the same name reads."""
    data = read(f"src/{path}.bin")
    head = f"""// Generated from src/{path}.bin at 6818f0cd: the Unicode 17.0.0 {what} that
// `tools/unicode.zig` writes. Do not edit.
namespace js.{path}

"""
    return head + const(name, data, public=True)


def js_order():
    rows = "".join(f"    {line}\n" for line in read("src/order.txt").decode().splitlines())
    head = """// The own properties of each builtin object in their order, from src/order.txt at 6818f0cd.
namespace js.order

const TABLE: str = \"\"\"
"""
    return head + rows + '    """\n'


def strings(name, items):
    text = ", ".join(f'"{item}"' for item in items)
    # A tag or a word holds hyphens, which are no place to break a line.
    lines = textwrap.fill(text, WIDTH, initial_indent="    ", subsequent_indent="    ", break_on_hyphens=False)
    return f"const {name}: [str; {len(items)}] = [\n{lines},\n]\n\n"


def names(data, count):
    """`count` lists of names: each a count byte, then the names with a zero after each."""
    lists, at = [], 0
    for _ in range(count):
        size, at = data[at], at + 1
        found = []
        for _ in range(size):
            end = data.index(b"\0", at)
            found.append(data[at:end].decode())
            at = end + 1
        lists.append(found)
    assert at == len(data)
    return lists


def rules(data):
    """The ranges that a prefix and the code point's digits name."""
    out, at = [], 0
    while at < len(data):
        start, end, size = struct.unpack_from("<IIB", data, at)
        prefix = data[at + 9 : at + 9 + size].decode()
        out.append(f'    Rule {{ start: {start:#x}, end: {end:#x}, prefix: "{prefix}" }},\n')
        at += 9 + size
    assert at == len(data)
    return out


def python_ucd():
    """The sections of `ucd.bin`, whose layout `tools/unicode_python.zig` documents."""
    data = read("src/python/ucd.bin")
    assert data[:8] == b"zembedpy"
    order = "values records props decomp numeric values_f64 name_index names algorithmic aliases old words corrections"
    at = dict(zip(order.split(), struct.iter_unpack("<II", data[8 : 8 + 13 * 8])))
    part = {name: data[start : start + size] for name, (start, size) in at.items()}
    out = """// Generated from src/python/ucd.bin at 540b43a6: the sections of the Unicode 17.0.0 character database that
// `tools/unicode_python.zig` writes and documents. Do not edit.
namespace python.ucd

"""
    for name, items in zip(["CATEGORIES", "DIRECTIONS", "WIDTHS", "TAGS"], names(part["values"], 4)):
        out += strings(name, items)
    out += "// The words that a byte from 0x80 stands for in a shortened name.\n"
    out += strings("COMMON_WORDS", names(part["words"], 1)[0])
    ranges = rules(part["algorithmic"])
    out += f"const RULES: [Rule; {len(ranges)}] = [\n{''.join(ranges)}]\n\n"
    pairs = list(struct.iter_unpack("<II", part["corrections"]))
    out += f"const CORRECTIONS: [(u32, u32); {len(pairs)}] = [\n"
    out += "".join(f"    ({a:#x}, {b:#x}),\n" for a, b in pairs) + "]\n\n"
    for name, section in [
        ("RECORDS", "records"),
        ("PROPS", "props"),
        ("OLD", "old"),
        ("NUMERIC", "numeric"),
        ("NUMERIC_VALUES", "values_f64"),
        ("DECOMPOSITIONS", "decomp"),
        ("NAME_INDEX", "name_index"),
        ("NAMES", "names"),
        ("ALIASES", "aliases"),
    ]:
        out += const(name, part[section])
    return out


def embedded(name):
    """`builtins.js` or `modules.js`, which the engine compiles."""
    data = read(f"src/{name}.js")
    return f"""// Generated by blood/tools/embed/embed.zig from src/{name}.js. Do not edit.
namespace js.engine

pub const {name.upper()}_JS: [u8; {len(data)}] = {literal(data, {10: chr(92) + "n"})}
"""


def layout(digest):
    """The engine's digest and where each guarded function starts."""
    if digest is None:
        digest = int(re.search(rb"LAYOUT: u64 = 0x([0-9a-f]+)", read(LAYOUT)).group(1), 16)
    builtins = read("src/builtins.js")
    starts = "".join(f"pub const {name}: u32 = {builtins.index(text)}\n" for name, text in STARTS)
    return f"""// Generated by blood/tools/embed/embed.zig from src/. Do not edit.
namespace js.engine

/// The digest of the engine's representation, which src/fingerprint.zig derives from the
/// Zig types. A checkpoint's fingerprint covers it, so both engines state the same one.
pub const LAYOUT: u64 = 0x{digest:x}

// Where each guarded function starts in `builtins.js`, as its code's `text_start`.
{starts}"""


def scripts():
    """What each generator writes. It runs in a tree of its own, so it changes no file here."""
    with tempfile.TemporaryDirectory() as tree:
        # The generators find their files from their own place, so that is a copy.
        shutil.copytree(os.path.join(ROOT, "blood/tools/pylib"), os.path.join(tree, "blood/tools/pylib"))
        for path in ["src", "blood/python/names.blood", "blood/python/nat_args.blood"]:
            link = os.path.join(tree, path)
            os.makedirs(os.path.dirname(link), exist_ok=True)
            os.symlink(os.path.abspath(os.path.join(ROOT, path)), link)
        os.makedirs(os.path.join(tree, "blood/pylib"))
        for script, path in SCRIPTS.items():
            subprocess.run([sys.executable, os.path.join(tree, "blood/tools/pylib", script)], check=True)
            with open(os.path.join(tree, path)) as f:
                yield path, f.read()


def tables(digest):
    yield "blood/js/unicode_data.blood", js_blob("unicode", "UNICODE", "property tables")
    yield "blood/js/mappings_data.blood", js_blob("mappings", "MAPPINGS", "case and normalization tables")
    yield "blood/js/order_data.blood", js_order()
    yield "blood/js/engine/builtins_js.blood", embedded("builtins")
    yield "blood/js/engine/modules_js.blood", embedded("modules")
    yield LAYOUT, layout(digest)
    yield "blood/python/ucd/data.blood", python_ucd()
    yield from scripts()


def main():
    args = sys.argv[1:]
    check = "--check" in args
    rest = [a for a in args if a != "--check"]
    if len(rest) > 1 or any(a.startswith("-") for a in rest):
        sys.exit(__doc__)
    stale = 0
    for path, text in tables(int(rest[0], 16) if rest else None):
        same = read(path) == text.encode()
        stale += not same
        print(f"{'same' if same else 'differs' if check else 'written'} {path}")
        if not check and not same:
            with open(os.path.join(ROOT, path), "w") as f:
                f.write(text)
    if check and stale:
        sys.exit(f"tables: {stale} files differ from their sources")


main()
