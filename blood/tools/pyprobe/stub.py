"""Copies src/python to DIR with the natives that Blood lacks replaced by Blood's stubs.

usage: python3 blood/tools/pyprobe/stub.py DIR

A native whose id has no arm in the `native` function of its Blood file raises the
NotImplementedError that `natives.missing` raises in Blood, so both programs run any source to the
same output, fuel and heap while the port is not whole. A new arm in Blood needs no change here.
"""
import os
import re
import shutil
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../..")
BLOOD = os.path.join(ROOT, "blood/python")


def ported(name):
    """The ids of the arms of `native` in the Blood file `name`, or None when it has no fallback."""
    with open(os.path.join(BLOOD, name + ".blood")) as f:
        text = f.read()
    body = text[text.index("pub fn native("):]
    body = body[:body.index("\n}\n")]
    if "natives.missing(" not in body:
        return None
    return {int(i) for arm in re.findall(r"(?m)^        ([\d |]+) =>", body) for i in arm.split("|")}


def waits(name, function):
    """Whether `function` in the Blood file `name` still says that its port is due."""
    with open(os.path.join(BLOOD, name + ".blood")) as f:
        text = f.read()
    return "Not ported yet" in text[:text.index(f"pub fn {function}(")].rsplit("\n\n", 1)[-1]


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
    checks = ""
    for n in re.findall(r"(\w+)\.entries", re.search(r"pub const all = (.*?);", open(natives).read()).group(1)):
        live = ported(n)
        if live is not None:
            known = "".join(f" and index != at + {i}" for i in sorted(live))
            checks += f"    if (index >= at and index < at + {n}.entries.len{known}) return missing(vm, index - at, a);\n"
        checks += f"    at += {n}.entries.len;\n"
    edit(natives, "    return e.func(vm, a);\n}\n", f"""    var at: usize = 0;
{checks}    return e.func(vm, a);
}}

fn missing(vm: *Vm, id: usize, a: Args) Err {{
    return vm.raiseFmt(.NotImplementedError, "native {{d}} of {{d}} arguments is not ported", .{{ id, a.count() }});
}}
""")
    if waits("nat_str", "percent_fast"):
        opening(out, "nat_str.zig", "pub fn percentFast(", "if (fmt_v != .empty) return null;")
    if waits("nat_ucd", "lookup_key"):
        opening(out, "nat_ucd.zig", "pub fn lookupKey(", "if (raw.len < 1 << 32) return null;")
    if waits("nat_ucd", "identifier"):
        opening(out, "nat_ucd.zig", "pub fn identifier(", "if (s.len < 1 << 32) return text.intern(vm, s);")


main()
