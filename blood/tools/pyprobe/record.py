"""Records what Zig answers for each program in `programs`, as the vectors of `vm_tests.blood`, or in
`natives`, as those of `native_tests.blood`.

usage: python3 blood/tools/pyprobe/record.py PROBE [natives]

PROBE is `pyprobe`, which `tools/reference.sh` builds. Run it again only when a program is new.
"""
import glob
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
GROUP = sys.argv[2] if len(sys.argv) > 2 else "programs"
NAME = {"programs": "vm_vectors_tests", "natives": "native_vectors_tests"}[GROUP]
OUT = next(p for p in pathlib.Path(__file__).resolve().parents if (p / "include/zembed.h").is_file()) / f"blood/python/{NAME}.blood"
# A small heap forces collections in the programs that allocate much.
RUNS = [(16777216, 5000000), (1703936 if GROUP == "programs" else 4800000, 5000000)]


def literal(data):
    plain = {10: "\\n", 34: '\\"', 92: "\\\\"}
    return "".join(plain.get(c) or (chr(c) if 32 <= c < 127 else f"\\x{c:02x}") for c in data)


def main():
    probe = sys.argv[1]
    paths = sorted(glob.glob(os.path.join(HERE, GROUP, "*.py")))
    sources = [open(p, "rb").read() for p in paths]
    with tempfile.NamedTemporaryFile() as pack:
        pack.write(b"".join(b"m" + struct.pack("<I", len(s)) + s for s in sources))
        pack.flush()
        answers = []
        for memory, fuel in RUNS:
            out = subprocess.run([probe, "run", pack.name, "0", str(memory), str(fuel), "100000"],
                                 capture_output=True, check=True).stdout
            answers.append(re.split(rb"(?m)^# \d+\n", out)[1:])
    rows = []
    for i, path in enumerate(paths):
        name = os.path.basename(path)[:-3]
        runs = []
        for (memory, fuel), answer in zip(RUNS, answers):
            m = re.match(rb"status (\d+) none fuel (\d+) top (\d+) ids (\d+) collections (\d+) heap (\w+)\nstdout (\d+)\n",
                         answer[i])
            status, left, top, _, collections, heap, n = m.groups()
            rest = answer[i][m.end():]
            stdout = rest[:int(n)]
            stderr = rest[int(n):].split(b"\n", 2)[2][:-1]
            runs.append(f"Run {{ memory: {memory}, status: {int(status)}, fuel: {fuel - int(left)}, top: {int(top)}, "
                        f"collections: {int(collections)}, heap: 0x{heap.decode()} }}")
        assert b"is not ported" not in stderr
        rows.append(f"""    Vector {{
        name: "{name}",
        source: b"{literal(sources[i])}",
        stdout: b"{literal(stdout)}",
        stderr: b"{literal(stderr)}",
        runs: [
            {runs[0]},
            {runs[1]},
        ],
    }},
""")
    with open(OUT, "w") as f:
        f.write(f"""// What the Zig engine of src/python answers for the programs in blood/tools/pyprobe/{GROUP}: the
// output, the fuel each used, the heap's top, the collections and a hash of the heap.
//
// Recorded by blood/tools/pyprobe/record.py at 8c3c2fcc. Do not edit.
namespace python.{NAME}

@derive(Copy, Eq, Show)
pub struct Run {{ memory: u32, status: u32, fuel: u64, top: u32, collections: u32, heap: u64 }}

pub struct Vector {{ name: str, source: [u8], stdout: [u8], stderr: [u8], runs: [Run; 2] }}

pub const VECTORS: [Vector; {len(rows)}] = [
{"".join(rows)}]
""")


main()
