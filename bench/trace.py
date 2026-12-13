"""Sample the checked Zig runner's children on Linux, separately from timing runs."""

import csv
import os
from pathlib import Path
import subprocess
import sys
import time


def observe(runner, names, interval):
    children = Path(f'/proc/{runner.pid}/task/{runner.pid}/children')
    start = {}
    ticks = os.sysconf('SC_CLK_TCK')
    while runner.poll() is None:
        try:
            for pid in children.read_text().split():
                proc = Path('/proc') / pid
                exe = (proc / 'exe').readlink()
                if exe not in names:
                    continue
                stat = (proc / 'stat').read_text().rsplit(')', 1)[1].split()
                memory = (proc / 'smaps_rollup').read_text().splitlines()
                now = time.monotonic_ns()
                rss = next(int(s.split()[1]) for s in memory if s.startswith('Rss:'))
                cpu = (int(stat[11]) + int(stat[12])) / ticks
                elapsed = (now - start.setdefault(pid, now)) / 1e9
                yield names[exe], elapsed, cpu, rss / 1024
        except (FileNotFoundError, ProcessLookupError):
            # The final sample can overlap process exit.
            pass
        time.sleep(interval)
    if runner.returncode:
        raise subprocess.CalledProcessError(runner.returncode, runner.args)


def capture(case, djs, qjs):
    cell = 'zig-out/bin/zembed-cell'
    args = ['zig-out/bin/bench', '--bench', '1', '--zjs', cell, '--filter', case,
            '--snap', 'unused']
    names = {Path(cell).resolve(): 'zembed'}
    interval = 0.005
    if case.startswith('stream-'):
        args.extend(['--djs', djs, '--qjs', qjs])
        names.update({Path(djs).resolve(): 'djs', Path(qjs).resolve(): 'quickjs'})
        interval = 0.001
    with subprocess.Popen(args) as runner:
        rows = list(observe(runner, names, interval))
    for engine in names.values():
        if sum(row[0] == engine for row in rows) < 5:
            raise ValueError(f'Incomplete trace: {case}, {engine}')
    return [(case, *row) for row in rows]


if __name__ == '__main__':
    traces = []
    for case in ('stream-batches', 'stream-pages', 'soak-counter', 'soak-objects', 'soak-tools'):
        traces.extend(capture(case, *sys.argv[1:]))
    with Path('bench/trace.csv').open('w') as file:
        writer = csv.writer(file, lineterminator='\n')
        writer.writerow(['case', 'engine', 'elapsed_s', 'cpu_s', 'rss_mib'])
        writer.writerows(traces)
