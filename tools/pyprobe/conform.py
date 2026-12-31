"""Runs the conformance cases of tests/python on the Zig and the Blood Python and compares both with
CPython's goldens and with each other, in status, output, fuel, heap and the files a case leaves.

conform.py ZIG BLOOD [full | plain] [PREFIX]    from the repository's root

ZIG is `pyprobe`, which `tools/reference.sh` builds, and BLOOD is `blood/apps/py_probe`. The files of a case are its
suite's directory under /work/<suite>. A case that stops a program counts as failed, and the run goes
on after it.
"""
import os, re, struct, subprocess, sys, tempfile

ROOT = "tests/python"
MEMORY, FUEL, SLICE = 64 << 20, 400_000_000, 10_000_000


def goldens():
    """The cases that count, by suite: name, status, output and the last line of the errors."""
    with open(f"{ROOT}/groups.txt") as f:
        left_out = {line.split("\t")[0] for line in f if line.strip() and line[0] != "#"}
    suites = {}
    for file in sorted(os.listdir(f"{ROOT}/goldens")):
        data, at = open(f"{ROOT}/goldens/{file}", "rb").read(), 0
        while at < len(data):
            end = data.index(b"\n", at)
            _, name, *fields = data[at:end].decode().split(" ")
            status, out, err, _ = (int(f.split("=")[1]) for f in fields)
            body = end + 1
            suite, script = name.split("/", 1)
            if name not in left_out:
                suites.setdefault(suite, []).append((script, status, data[body:body + out], data[body + out:body + out + err]))
            at = body + out + err + 1
    return suites


def volume(suite):
    """The suite's directory as entries: a kind byte, the lengths of the path and the data, and both."""
    out = []
    def entry(kind, path, data=b""):
        path = path.encode()
        out.append(kind + struct.pack("<II", len(path), len(data)) + path + data)
    entry(b"d", "/")
    entry(b"d", "/work")
    base = f"{ROOT}/micropython/{suite}"
    for directory, below, files in sorted(os.walk(base)):
        at = f"/work/{suite}" + directory[len(base):]
        entry(b"d", at)
        for name in sorted(files):
            entry(b"f", f"{at}/{name}", open(f"{directory}/{name}", "rb").read())
    return b"".join(out)


def pack(records):
    return b"".join(b"m" + struct.pack("<I", len(r)) + r for r in records)


def run(program, volume_path, cwd, pack_path, count, mode, limits=(MEMORY, FUEL, SLICE)):
    """What `program` writes for each record, or its last error for one that stops it."""
    records, start = {}, 0
    while start < count:
        done = subprocess.run(
            [program, "cases", volume_path, cwd, pack_path, str(start), *map(str, limits), mode], capture_output=True)
        parts = re.split(rb"(?m)^# (\d+)\n(?=status |no room|\Z)", done.stdout)
        records.update((int(k), v) for k, v in zip(parts[1::2], parts[2::2]))
        if done.returncode == 0:
            break
        last = max(records, default=start)
        records[last] = b"STOPPED " + done.stderr[:300]
        start = last + 1
    return records


def parsed(record):
    """A record's status, output and last line of errors."""
    head = re.match(rb"status (\d+) (\w+) .*\nstdout (\d+)\n", record)
    if not head:
        return None
    out = record[head.end():head.end() + int(head[3])]
    rest = record[head.end() + len(out) + 1:]
    line = rest.index(b"\n")
    err = rest[line + 1:line + 1 + int(rest[7:line])]
    status = {b"fuel": 124, b"memory": 137}.get(head[2], int(head[1]))
    return status, out, err.rstrip(b"\n").rsplit(b"\n", 1)[-1]


def main():
    programs = {"zig": sys.argv[1], "blood": sys.argv[2]}
    mode = sys.argv[3] if len(sys.argv) > 3 else "plain"
    prefix = sys.argv[4] if len(sys.argv) > 4 else ""
    total, passed, errors, differ = 0, dict.fromkeys(programs, 0), dict.fromkeys(programs, 0), 0
    with tempfile.TemporaryDirectory() as work:
        for suite, cases in goldens().items():
            cases = [c for c in cases if f"{suite}/{c[0]}".startswith(prefix)]
            if not cases:
                continue
            open(f"{work}/volume", "wb").write(volume(suite))
            sources = [open(f"{ROOT}/micropython/{suite}/{c[0]}", "rb").read() for c in cases]
            open(f"{work}/pack", "wb").write(pack(c[0].encode() + b"\n" + s for c, s in zip(cases, sources)))
            got = {k: run(p, f"{work}/volume", f"/work/{suite}", f"{work}/pack", len(cases), mode) for k, p in programs.items()}
            total += len(cases)
            for i, (name, status, out, err) in enumerate(cases):
                for k in programs:
                    r = parsed(got[k].get(i, b""))
                    ok = r is not None and r[:2] == (status, out)
                    passed[k] += ok
                    errors[k] += r is not None and r[2] == err
                    if not ok:
                        print(k, f"fails {suite}/{name}", (r[0], r[2]) if r else got[k].get(i, b"")[:200])
                if got["zig"].get(i) != got["blood"].get(i):
                    differ += 1
                    heads = [got[k].get(i, b"").split(b"\n")[0][:120].decode() for k in programs]
                    print(f"differ {suite}/{name}", *heads, sep="\n    ")
    print(f"{total} cases;", "; ".join(f"{k} passes {passed[k]}, last error line alike {errors[k]}" for k in programs), f"; {differ} differ")
    sys.exit(differ > 0 or min(passed.values()) < total)


if __name__ == "__main__":
    main()
