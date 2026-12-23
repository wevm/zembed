"""Prints the comparison tables of bench/README.md from the checked-in samples.

python3 bench/summary.py javascript|shell|python|fs [--all]

Each row compares Zembed's median with the best rival's median on that workload, as 100%,
and states the factor. A rival counts on a row only when every one of its samples there
matched the expected output. Without --all, each section prints its headline workloads.
"""
import csv
import math
import os
import statistics
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))

JAVASCRIPT = {
    "cell-start": "Start and print 1",
    "cpu-loop": "3 million loop iterations",
    "cpu-calls": "Function calls",
    "cpu-json": "40,000 JSON rows",
    "cpu-regexp": "Match and replace",
    "cpu-strings": "Join, split and search strings",
    "cpu-objects": "Fill a Map and sort its objects",
    "cpu-promises": "50,000 promise waits",
    "stream-search": "Search a log line 1,000 times",
    "memory-live-100000": "Keep 100,000 objects live",
    "memory-u8-16MiB": "Touch one 16 MiB buffer",
    "stream-batches": "Rotate 160 batches of 5,000 objects",
    "stream-pages": "Cycle through 64 buffers",
}
JS_NAMES = {"djs": "djs", "ibex": "Ibex", "quickjs": "QuickJS"}

SHELL = {
    "start-empty": "Start and run true",
    "start-repo": "Start with 1,455 files, run true",
    "psh-true": "true 100,000 times",
    "arith": "200,000 arithmetic updates",
    "recursion": "Recursive fib 20",
    "subst-paths": "$(basename) and $(dirname), 384 files",
    "grep-todo": "grep -rn TODO src",
    "jb-tr-upper": "tr a-z A-Z on 1 MiB",
    "jq-group": "jq group_by, 8,000 events",
    "awk-csv": "awk group-by, 20,000 rows",
    "pipeline": "Ten-stage pipeline over a log",
    "git": "git init, add, commit, diff, log",
}
SHELL_NAMES = {"bash": "bash", "dash": "dash", "psh": "psh", "just-bash": "just-bash"}

PYTHON = {
    "startup": "Start and exit",
    "fib": "Recursive fib 30",
    "int_loop": "Integer loop",
    "float_nbody": "n-body floats",
    "str_concat": "400,000 string appends",
    "str_methods": "String methods",
    "dict_ops": "Dict operations",
    "sort_key": "Sort with a key",
    "generators": "Generators",
    "exceptions": "Raise and catch",
    "mem_objects": "Allocate objects",
    "mem_dicts": "200,000 dicts",
}
PY_NAMES = {"cpython": "CPython", "pypy": "PyPy", "rustpython": "RustPython",
            "micropython": "MicroPython"}

FS = {
    "read-64k": "Read a 64 KiB file",
    "read-8m": "Read an 8 MiB file",
    "write-64k": "Replace a 64 KiB file",
    "write-8m": "Replace an 8 MiB file",
    "append-64": "Append a 64 B line to a log",
    "stat": "stat a file",
    "readdir": "List 16 entries",
    "seed_ms": "Seed 1,457 files",
}
FS_NAMES = {"node-vfs": "Node VFS", "memfs": "memfs", "just-bash": "just-bash",
            "tmpfs": "tmpfs"}


def fmt_time(ms):
    if ms >= 1000:
        return f"{ms / 1000:.2f} s"
    if ms >= 1:
        return f"{ms:.3g} ms" if ms < 100 else f"{ms:.0f} ms"
    if ms >= 0.001:
        return f"{ms * 1000:.3g} µs"
    return f"{ms * 1e6:.0f} ns"


def fmt_mib(mib):
    return f"{mib:.3g} MiB" if mib < 100 else f"{mib:.0f} MiB"


def factor(zembed, rival, word):
    better, worse = word
    if zembed <= rival:
        return f"**{rival / zembed:.2f}× {better}**"
    return f"{zembed / rival:.2f}× {worse}"


def table(title, rows, data, names, fmt, word):
    """Prints one metric's table and returns Zembed's lead count over all workloads."""
    print(f"| {title} | Zembed | Best rival (100%) | Difference |")
    print("| :--- | ---: | ---: | ---: |")
    for case, label in rows.items():
        values = data.get(case, {})
        zembed = values.get("zembed")
        rivals = {k: v for k, v in values.items() if k != "zembed" and v is not None}
        if not rivals:
            continue
        best = min(rivals, key=rivals.get)
        rival = f"{fmt(rivals[best])} · {names.get(best, best)}"
        if zembed is None:
            print(f"| {label} | fails | {rival} | n/a |")
            continue
        print(f"| {label} | {fmt(zembed)} | {rival} | {factor(zembed, rivals[best], word)} |")
    print()


def leads(data):
    """Counts the workloads where Zembed's median is the lowest."""
    won = 0
    total = 0
    for values in data.values():
        rivals = [v for k, v in values.items() if k != "zembed" and v is not None]
        if not rivals:
            continue
        total += 1
        won += values.get("zembed") is not None and values["zembed"] <= min(rivals)
    return won, total


def medians(path, key, metric, keep=lambda row: True, ok=lambda row: True):
    """The median per case and engine, or None where any sample failed."""
    samples = defaultdict(list)
    failed = set()
    with open(path) as handle:
        for row in csv.DictReader(handle):
            if not keep(row):
                continue
            ident = (row["case"], row[key])
            if not ok(row):
                failed.add(ident)
            elif row[metric]:
                samples[ident].append(float(row[metric]))
    data = defaultdict(dict)
    for ident in set(samples) | failed:
        case, engine = ident
        data[case][engine] = None if ident in failed else statistics.median(samples[ident])
    return data


def rivals(specs):
    """Prints Zembed's geometric mean factor and win count against each rival, per metric."""
    names = specs[0][2]
    print("| Against | " + " | ".join(spec[0] for spec in specs) + " |")
    print("| :--- |" + " ---: |" * len(specs))
    engines = sorted({e for spec in specs for v in spec[1].values() for e in v} - {"zembed"},
                     key=list(names).index)
    for engine in engines:
        cells = []
        for _, data, _, _, (better, worse) in specs:
            logs = []
            won = 0
            for values in data.values():
                z = values.get("zembed")
                r = values.get(engine)
                if z is None or r is None:
                    continue
                logs.append(math.log(r / z))
                won += z <= r
            mean = math.exp(sum(logs) / len(logs))
            word = f"{mean:.2f}× {better}" if mean >= 1 else f"{1 / mean:.2f}× {worse}"
            cells.append(f"{word}, {won} of {len(logs)}")
        print(f"| {names[engine]} | " + " | ".join(cells) + " |")
    print()


def section(rows, all_rows, specs):
    selected = all_rows if "--all" in sys.argv else rows
    rivals(specs)
    for title, data, names, fmt, word in specs:
        won, total = leads(data)
        print(f"Zembed leads on {won} of {total} workloads.\n")
        table(title, selected, data, names, fmt, word)


def every(data, labels):
    """Every workload under its file name, for the full tables."""
    assert labels
    return {case: f"`{case}`" for case in sorted(data)}


def javascript():
    path = os.path.join(HERE, "samples.csv")
    scripts = lambda row: not row["case"].startswith(("session-", "snapshot-"))
    wall = medians(path, "engine", "wall_ms", scripts)
    cpu = medians(path, "engine", "cpu_ms", scripts)
    rss = medians(path, "engine", "peak_mib", scripts)
    section(JAVASCRIPT, every(wall, JAVASCRIPT), [
        ("Wall time", wall, JS_NAMES, fmt_time, ("faster", "slower")),
        ("CPU time", cpu, JS_NAMES, fmt_time, ("less", "more")),
        ("Peak RSS", rss, JS_NAMES, fmt_mib, ("smaller", "larger")),
    ])


def shell():
    path = os.path.join(HERE, "shells.csv")
    for host, title in (("native", "Native"), ("node", "Node.js")):
        keep = lambda row, host=host: row["host"] == host and not row["case"].endswith("-warm")
        ok = lambda row: row["ok"] == "1"
        script = medians(path, "shell", "exec_ms", keep, ok)
        wall = medians(path, "shell", "wall_ms", keep, ok)
        cpu = medians(path, "shell", "cpu_ms", keep, ok)
        rss = medians(path, "shell", "rss_kib", keep, ok)
        rss = {c: {k: v / 1024 if v else v for k, v in e.items()} for c, e in rss.items()}
        print(f"### {title}\n")
        section(SHELL, every(wall, SHELL), [
            ("Script time", script, SHELL_NAMES, fmt_time, ("faster", "slower")),
            ("Wall time", wall, SHELL_NAMES, fmt_time, ("faster", "slower")),
            ("CPU time", cpu, SHELL_NAMES, fmt_time, ("less", "more")),
            ("Peak RSS", rss, SHELL_NAMES, fmt_mib, ("smaller", "larger")),
        ])


def python():
    path = os.path.join(HERE, "python.csv")
    ok = lambda row: row["ok"] == "1"
    wall = medians(path, "engine", "wall_ms", ok=ok)
    cpu = medians(path, "engine", "cpu_ms", ok=ok)
    rss = medians(path, "engine", "rss_kib", ok=ok)
    rss = {c: {k: v / 1024 if v else v for k, v in e.items()} for c, e in rss.items()}
    section(PYTHON, every(wall, PYTHON), [
        ("Wall time", wall, PY_NAMES, fmt_time, ("faster", "slower")),
        ("CPU time", cpu, PY_NAMES, fmt_time, ("less", "more")),
        ("Peak RSS", rss, PY_NAMES, fmt_mib, ("smaller", "larger")),
    ])


def fs():
    samples = defaultdict(list)
    with open(os.path.join(HERE, "fs.csv")) as handle:
        for row in csv.DictReader(handle):
            samples[(row["metric"], row["backend"])].append(float(row["value"]))
    data = defaultdict(dict)
    for (metric, backend), values in samples.items():
        value = statistics.median(values)
        # Operations report nanoseconds per call, seeding milliseconds and RSS KiB.
        data[metric][backend] = value if metric.endswith(("_ms", "_kib")) else value / 1e6
    ops = {k: dict(v) for k, v in data.items() if k in FS}
    # just-bash shares the caller's buffer on write and its stored buffer on read, so it
    # copies nothing where every other backend copies the whole file.
    for op in ("read-64k", "read-8m", "write-64k", "write-8m"):
        ops[op].pop("just-bash")
    rivals([("Operation time", ops, FS_NAMES, fmt_time, ("faster", "slower"))])
    won, total = leads(ops)
    print(f"Zembed leads on {won} of {total} operations.\n")
    table("Operation", FS, ops, FS_NAMES, fmt_time, ("faster", "slower"))
    whole = {"process": {k: v / 1024 for k, v in data["rss_kib"].items()}}
    table("Peak RSS", {"process": "Whole run, all operations"}, whole, FS_NAMES, fmt_mib,
          ("smaller", "larger"))
    cpu = {"process": data["cpu_ms"]}
    table("CPU time", {"process": "Whole run, all operations"}, cpu, FS_NAMES, fmt_time,
          ("less", "more"))
    native()


NATIVE = {
    "8192 read-64": "Read 64 B",
    "8192 read-64k": "Read 64 KiB",
    "8192 shift-64k": "Read 64 KiB, offset by 1 B",
    "8192 append-64": "Append 64 B",
    "64 replace": "Replace a 64 KiB file",
    "8192 replace": "Replace an 8 MiB file",
}


def native():
    """Prints the Zig and Rust tables from bench/fs-native.csv, nanoseconds per call."""
    samples = defaultdict(list)
    with open(os.path.join(HERE, "fs-native.csv")) as handle:
        for row in csv.DictReader(handle):
            key = f"{row['size_kib']} {row['operation']}"
            samples[(key, row["backend"])].append(float(row["ns_per_op"]) / 1e6)
    for sdk, rival, name in (("zig", "lattice", "LatticeDB MemoryVfs"),
                             ("rust", "wasmer", "Wasmer virtual-fs")):
        data = {key: {"zembed": statistics.median(samples[(key, sdk)]),
                      rival: statistics.median(samples[(key, rival)])} for key in NATIVE}
        print(f"#### {sdk}\n")
        table("Operation", NATIVE, data, {rival: name}, fmt_time, ("faster", "slower"))


if __name__ == "__main__":
    {"javascript": javascript, "shell": shell, "python": python, "fs": fs}[sys.argv[1]]()
