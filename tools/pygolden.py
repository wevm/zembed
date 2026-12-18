#!/usr/bin/env python3
"""Records the CPython goldens of the Python conformance corpus, one file per suite.

Usage: python3 tools/pygolden.py /path/to/python3.15

Each script under tests/python/micropython/<suite> runs three times in a fresh copy of its
suite directory, with PYTHONHASHSEED=0, -B, LC_ALL=C.UTF-8, an empty stdin and a 2 GiB
address-space limit. A record whose runs differ carries flaky=1. The record format is
`@@ <id> status=<n> out=<bytes> err=<bytes> flaky=<0|1>`, then the stdout bytes, the last
line of stderr and a newline. tools/pyspec.zig reads it.
"""
import concurrent.futures
import os
import resource
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests", "python")
CORPUS = os.path.join(ROOT, "micropython")
OUT = os.path.join(ROOT, "goldens")


def limit():
    resource.setrlimit(resource.RLIMIT_AS, (2 << 30, 2 << 30))


def run_once(python, suite, name):
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.join(tmp, suite)
        shutil.copytree(os.path.join(CORPUS, suite), work)
        env = {"PYTHONHASHSEED": "0", "PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8", "HOME": tmp}
        try:
            p = subprocess.run([python, "-B", name], cwd=work, stdin=subprocess.DEVNULL,
                               capture_output=True, timeout=20, env=env, preexec_fn=limit)
        except subprocess.TimeoutExpired:
            return None
        err = p.stderr.rstrip(b"\n").split(b"\n")[-1] if p.stderr else b""
        return (p.returncode, p.stdout, err)


def record(python, case):
    suite, name = case
    runs = [run_once(python, suite, name) for _ in range(3)]
    return (suite, name, runs[0], runs[0] is None or any(r != runs[0] for r in runs))


def main():
    python = sys.argv[1]
    suites = sorted(d for d in os.listdir(CORPUS) if os.path.isdir(os.path.join(CORPUS, d)))
    cases = [(s, f) for s in suites for f in sorted(os.listdir(os.path.join(CORPUS, s)))
             if f.endswith(".py")]
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
        results = list(pool.map(lambda case: record(python, case), cases))
    by_suite = {}
    for suite, name, res, flaky in results:
        by_suite.setdefault(suite, []).append((name, res, flaky))
    for suite, items in by_suite.items():
        with open(os.path.join(OUT, suite + ".golden"), "wb") as f:
            for name, res, flaky in items:
                status, out, err = res if res is not None else (124, b"", b"timeout")
                status = status if status >= 0 else 128 - status
                f.write(b"@@ %s/%s status=%d out=%d err=%d flaky=%d\n" % (
                    suite.encode(), name.encode(), status, len(out), len(err), int(flaky)))
                f.write(out + err + b"\n")
    print(len(results), "cases")


if __name__ == "__main__":
    main()
