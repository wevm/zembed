"""Copies src/python to DIR with the natives that Blood lacks replaced by Blood's stubs.

usage: python3 blood/tools/pyprobe/stub.py DIR

A native in a file listed in `UNPORTED` raises the NotImplementedError that `natives.missing` raises
in Blood, so both programs run any source to the same output, fuel and heap while the port is not
whole. Remove a file's name here in the change that ports it.
"""
import os
import re
import shutil
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../..")
UNPORTED = [
    "nat_num", "nat_str", "nat_coll", "nat_misc", "nat_lib", "nat_sre", "nat_codecs", "nat_ucd",
    "nat_hash", "nat_bin", "nat_struct", "nat_rand", "nat_zlib", "nat_lzma", "nat_bz2", "nat_ast",
    "nat_array", "nat_io", "nat_csv",
]


def edit(path, old, new):
    with open(path) as f:
        text = f.read()
    assert text.count(old) == 1, (path, old)
    with open(path, "w") as f:
        f.write(text.replace(old, new))


def opening(out, name, function, line):
    """Puts `line` first in `function`."""
    path = os.path.join(out, name)
    with open(path) as f:
        text = f.read()
    at = text.index("{\n", text.index(function)) + 2
    with open(path, "w") as f:
        f.write(text[:at] + "    " + line + "\n" + text[at:])


def main():
    out = sys.argv[1]
    shutil.rmtree(out, ignore_errors=True)
    shutil.copytree(os.path.join(ROOT, "src/python"), out)
    natives = os.path.join(out, "natives.zig")
    checks = "".join(
        f"    if (index >= at and index < at + {n}.entries.len) return missing(vm, index - at, a);\n"
        f"    at += {n}.entries.len;\n" if n in UNPORTED else f"    at += {n}.entries.len;\n"
        for n in re.findall(r"(\w+)\.entries", re.search(r"pub const all = (.*?);", open(natives).read()).group(1))
    )
    edit(natives, "    return e.func(vm, a);\n}\n", f"""    var at: usize = 0;
{checks}    return e.func(vm, a);
}}

fn missing(vm: *Vm, id: usize, a: *const Args) Err {{
    return vm.raiseFmt(.NotImplementedError, "native {{d}} of {{d}} arguments is not ported", .{{ id, a.count() }});
}}
""")
    if "nat_str" in UNPORTED:
        opening(out, "nat_str.zig", "pub fn percentFast(", "if (fmt_v != .empty) return null;")
    if "nat_ucd" in UNPORTED:
        opening(out, "nat_ucd.zig", "pub fn lookupKey(", "if (raw.len < 1 << 32) return null;")
        opening(out, "nat_ucd.zig", "pub fn identifier(", "if (s.len < 1 << 32) return text.intern(vm, s);")


main()
