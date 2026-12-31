"""Times each workload in bench/python/workloads on each Python, one fresh process per sample.

bench/programs.sh /tmp/zembed-programs python
python3 bench/python/run.py --bench /tmp/zembed-programs/bench --rounds 5 --samples bench/python.csv \
    zembed=/tmp/zembed-programs/bench-python-host cpython=PATH pypy=PATH rustpython=PATH \
    micropython="PATH -X heapsize=128M"

The reference engine, CPython by default, runs each workload once before timing, and its
stdout and status define the expected SHA-256. A sample that differs or runs past 60 s fails, and
the runner stops timing that engine on that workload. Each round rotates the first engine.
Each row records spawn-to-exit wall time, and child user plus system CPU and peak RSS.
"""
import argparse
import csv
import hashlib
import os
import shlex
import shutil
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
TIMEOUT_S = 60
TMP = tempfile.mkdtemp()


def sample(bench, cmd):
    """Runs one sample, returning (digest, wall_ms, cpu_ms, rss_kib) or None.

    Linux records the exec caller's resident set as the child's starting peak, so
    `bench usage` starts the child and reports its CPU and peak RSS.
    """
    report = os.path.join(TMP, "usage")
    cmd = [bench, "usage", report] + cmd
    read_end, write_end = os.pipe()
    null = os.open(os.devnull, os.O_WRONLY)
    actions = [(os.POSIX_SPAWN_DUP2, write_end, 1), (os.POSIX_SPAWN_DUP2, null, 2),
               (os.POSIX_SPAWN_CLOSE, read_end)]
    path = shutil.which(cmd[0]) or cmd[0]
    start = time.perf_counter()
    pid = os.posix_spawn(path, cmd, os.environ, file_actions=actions, setpgroup=0)
    os.close(write_end)
    os.close(null)
    # The group holds the interpreter that the launcher started, and the runner sleeps in
    # blocking reads so it takes no time from the child's core.
    timer = threading.Timer(TIMEOUT_S, os.killpg, (pid, 9))
    timer.start()
    chunks = []
    while chunk := os.read(read_end, 1 << 16):
        chunks.append(chunk)
    os.close(read_end)
    _, status = os.waitpid(pid, 0)
    wall = time.perf_counter() - start
    timer.cancel()
    if os.WIFSIGNALED(status) and os.WTERMSIG(status) == 9:
        return None
    code = os.waitstatus_to_exitcode(status)
    digest = hashlib.sha256(b"".join(chunks) + b"\0" + str(code).encode()).hexdigest()
    with open(report) as handle:
        cpu_us, rss, _ = handle.read().split()
    return digest, wall * 1e3, int(cpu_us) / 1e3, int(rss) // 1024


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bench", required=True, help="the program of blood/apps/bench")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--samples", default=os.path.join(HERE, "..", "python.csv"))
    parser.add_argument("--filter", default="")
    parser.add_argument("--reference", default="cpython")
    parser.add_argument("engines", nargs="+", help="NAME=COMMAND")
    options = parser.parse_args()
    engines = [(name, shlex.split(cmd)) for name, cmd in (e.split("=", 1) for e in options.engines)]
    root = os.path.join(HERE, "workloads")
    cases = sorted(f[:-3] for f in os.listdir(root) if f.endswith(".py") and options.filter in f)
    expected = {}
    for case in cases:
        result = sample(options.bench, dict(engines)[options.reference] + [os.path.join(root, case + ".py")])
        assert result is not None, case
        expected[case] = result[0]
    failed = set()
    with open(options.samples, "w", newline="") as out:
        writer = csv.writer(out)
        writer.writerow(["case", "engine", "round", "ok", "wall_ms", "cpu_ms", "rss_kib"])
        for round_index in range(options.rounds):
            for case_index, case in enumerate(cases):
                shift = (round_index + case_index) % len(engines)
                for name, cmd in engines[shift:] + engines[:shift]:
                    if (case, name) in failed:
                        continue
                    result = sample(options.bench, cmd + [os.path.join(root, case + ".py")])
                    ok = result is not None and result[0] == expected[case]
                    if not ok:
                        failed.add((case, name))
                        writer.writerow([case, name, round_index, 0, "", "", ""])
                        continue
                    _, wall, cpu, rss = result
                    writer.writerow([case, name, round_index, 1, f"{wall:.3f}", f"{cpu:.3f}", rss])
            out.flush()
            print(f"round {round_index + 1} of {options.rounds}", flush=True)
    for case, name in sorted(failed):
        print(f"failed: {name} {case}")


if __name__ == "__main__":
    main()
