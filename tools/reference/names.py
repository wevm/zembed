"""Writes the lists that the generators in `blood/tools/pylib` read, from the reference.

usage: python3 tools/reference/names.py HOME

HOME is the folder of `tools/reference.sh`. The lists hold what only Zig sources state:

- `natives.txt`: the table of natives, one line for each (`tools/reference/natives.zig`).
- `arguments.txt`: the kinds an argument can have, in order, then the kinds of the arguments of each
  native of `_native` that does not check its own.
- `modules.txt`: the library modules, in the order of the startup image.

The Blood engine owns the lists once Zig goes: a new native adds its line there by hand.
"""
import os
import pathlib
import re
import subprocess
import sys

OUT = next(p for p in pathlib.Path(__file__).resolve().parents if (p / "include/zembed.h").is_file()) / "blood/tools/pylib"


def arguments(text):
    body = text[text.index("const Kind = enum {") : text.index("fn holds(")]
    yield "kinds " + " ".join(re.findall(r"^    (\w+),$", body, re.M))
    for name, kinds in re.findall(r'\.name = "(\w+)", \.args = &\.\{(.*?)\} \}', text, re.S):
        yield " ".join([name] + re.findall(r"\.(\w+)", kinds))


def modules(text):
    listed = re.search(r"const library_names = \[_\]\[\]const u8\{(.*?)\};", text, re.S).group(1)
    return re.findall(r'"([^"]+)"', listed)


def main():
    home = sys.argv[1]

    def source(name):
        with open(os.path.join(home, "source/src/python", name)) as f:
            return f.read()

    natives = subprocess.run([os.path.join(home, "out/bin/natives")], check=True, capture_output=True, text=True)
    lists = {
        "natives.txt": natives.stdout.splitlines(),
        "arguments.txt": arguments(source("nat_args.zig")),
        "modules.txt": modules(source("imports.zig")),
    }
    for name, lines in lists.items():
        with open(os.path.join(OUT, name), "w") as f:
            f.write("".join(line + "\n" for line in lines))


main()
