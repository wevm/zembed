"""Trace resident memory and CPU over time for a few shell workloads, one run per shell.

Run `zig build bench-shells` first: this reads its fixture and scripts from the scratch
directory. Every line shows one idle second after the work: native shells run `sleep 1` after
the script, and the runtime hosts wait for `ZEMBED_BENCH_IDLE_MS`, since Zembed's `sleep`
advances its volume's clock without waiting. The observer sums RSS and CPU over the whole
process tree every 5 ms, since bash and dash fork a process per external command. It writes
bench/shells/trace.csv.
"""

import csv
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

bench = Path(__file__).resolve().parent
repo = bench.parent.parent
ticks = os.sysconf('SC_CLK_TCK')
cases = {'expansion': '-', 'jq-select': 'repo', 'sort-uniq': 'repo', 'cat-out': 'repo'}


def tree(pid):
    """The pids of `pid` and its live descendants."""
    out, todo = [], [pid]
    while todo:
        p = todo.pop()
        out.append(p)
        for task in Path(f'/proc/{p}/task').glob('*'):
            try:
                todo += [int(c) for c in (task / 'children').read_text().split()]
            except OSError:
                pass
    return out


def sample(pid):
    """Summed RSS in MiB and CPU seconds, counting each waited child in its parent."""
    rss = cpu = 0
    for p in tree(pid):
        try:
            stat = Path(f'/proc/{p}/stat').read_text().rsplit(')', 1)[1].split()
            rollup = Path(f'/proc/{p}/smaps_rollup').read_text().splitlines()
        except OSError:
            continue
        cpu += sum(int(stat[i]) for i in (11, 12, 13, 14)) / ticks
        rss += next(int(s.split()[1]) for s in rollup if s.startswith('Rss:')) / 1024
    return rss, cpu


def run(argv, cwd, env):
    child = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
    start = time.monotonic()
    rows = []
    while child.poll() is None:
        rss, cpu = sample(child.pid)
        if rss:
            rows.append((time.monotonic() - start, rss, cpu))
        time.sleep(.005)
    return rows


def argv(shell, host, binary, files, script, report):
    """The command the runner would spawn for one shell, without the work directory."""
    if host == 'native' and shell == 'zembed':
        return [binary, files, script, report]
    if host == 'native':
        return [binary, script]
    head = [binary, '--no-warnings'] if host == 'node' else [binary]
    return head + ['bench/shells/host.mjs', shell, files, script, report]


def main(scratch, shells):
    env = dict(LC_ALL='C', TZ='UTC', PATH=os.environ['PATH'], HOME=f'{scratch}/home',
               ZEMBED_BENCH_PSH=os.environ.get('ZEMBED_BENCH_PSH', ''),
               ZEMBED_BENCH_TS=os.environ.get('ZEMBED_BENCH_TS', ''))
    with (bench / 'trace.csv').open('w', newline='') as file:
        out = csv.writer(file)
        out.writerow(['case', 'shell', 'host', 't_s', 'rss_mib', 'cpu_s'])
        for case, fixture in cases.items():
            body = Path(f'{scratch}/scripts/{case}').read_text()
            script = Path(f'{scratch}/trace-{case}.sh')
            script.write_text(body)
            idle = Path(f'{scratch}/trace-{case}-idle.sh')
            idle.write_text(body + 'sleep 1\n')
            files = f'{scratch}/fixture' if fixture == 'repo' else '-'
            for spec in shells:
                shell, host, binary = spec.split('=', 2)
                cwd = repo
                if host == 'native' and shell != 'zembed':
                    cwd = Path(f'{scratch}/run/trace')
                    shutil.rmtree(cwd, ignore_errors=True)
                    if files == '-':
                        cwd.mkdir(parents=True)
                    else:
                        shutil.copytree(files, cwd)
                hosted = host != 'native' or shell == 'zembed'
                text = str(script if hosted else idle)
                rows = run(argv(shell, host, binary, files, text, f'{scratch}/report'), cwd,
                           {**env, 'ZEMBED_BENCH_IDLE_MS': '1000'} if hosted else env)
                out.writerows((case, shell, host, f'{t:.4f}', f'{r:.2f}', f'{c:.3f}')
                              for t, r, c in rows)
                print(case, shell, host, len(rows), file=sys.stderr)


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2:])
