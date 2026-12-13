"""Trace checked Linux workloads between two host barriers, before teardown."""

import csv
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


bench = Path(__file__).resolve().parent
ticks = os.sysconf('SC_CLK_TCK')
rotations = {'batches': (64, '2069422400:156:item4999'), 'pages': (144, '2484192')}


def workload(name):
    repeats, expected = rotations[name]
    source = (bench / f'{name}.js').read_text()
    return f'''
let count = 0
function text(value) {{
  if (String(value) !== '{expected}') throw Error('wrong result')
  count++
}}
function rotate() {{
{source}
}}
for (let i = 0; i < {repeats}; i++) rotate()
'''


def sample(pid):
    proc = Path('/proc') / str(pid)
    stat = (proc / 'stat').read_text().rsplit(')', 1)[1].split()
    memory = (proc / 'smaps_rollup').read_text().splitlines()
    rss = next(int(s.split()[1]) for s in memory if s.startswith('Rss:'))
    return (int(stat[11]) + int(stat[12])) / ticks, rss / 1024


def barrier(line, stage):
    reply = json.loads(line)
    if reply['status'] != 0:
        raise ValueError(reply)
    call, = reply['report']['calls']
    if call['tool'] != stage:
        raise ValueError(reply)
    resume = dict(id='trace', call=call['id'], value=1, failed=False)
    message = json.dumps(resume, separators=(',', ':')) + '\n'
    return str(json.loads(call['input'])), message.encode()


def observe(child, case, engine):
    session = case.startswith('soak-')
    cell = engine == 'zembed' and not session
    pid = child.pid
    deadline = time.monotonic() + 120
    if cell:
        source = 'await tools.start(1);\n' + workload(case) + 'await tools.stop(count);'
        child.stdin.write((json.dumps(dict(id='trace', source=source)) + '\n').encode())
    while select.select([child.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
        first = child.stdout.readline().strip()
        if not first.startswith(b'gc '):
            break
    else:
        raise TimeoutError('No start marker')
    resume = b'\n'
    if session and first.startswith(b'ready '):
        pid = int(first.split()[1])
    elif cell:
        value, resume = barrier(first, 'start')
        if value != '1':
            raise ValueError(first)
    elif first != b'ready' or session:
        raise ValueError(first)

    return pid, resume


def record(child, case, engine):
    pid, resume = observe(child, case, engine)
    session = case.startswith('soak-')
    cell = engine == 'zembed' and not session
    start = time.monotonic()
    deadline = start + 120
    rows = [(0, 'active', *sample(pid), '', '')]
    child.stdin.write(resume)
    next_poll = start + .005
    while time.monotonic() < deadline:
        if time.monotonic() >= next_poll:
            now = time.monotonic()
            rows.append((now - start, 'active', *sample(pid), '', ''))
            next_poll = now + .005
        if not select.select([child.stdout], [], [], max(0, next_poll - time.monotonic()))[0]:
            continue
        line = child.stdout.readline().strip()
        if not line.startswith(b'gc '):
            break
        _, kind, used, size = line.decode().split()
        rows.append((time.monotonic() - start, kind, '', '', int(used) or '', int(size) or ''))
    else:
        raise TimeoutError('No finish marker')
    if cell:
        value, resume = barrier(line, 'stop')
    else:
        value = line.decode()
    if value != ('done' if session else str(rotations[case][0])):
        raise ValueError((case, engine, value))

    # The child cannot exit normally until the observer releases this second barrier.
    finish = time.monotonic()
    while True:
        now = time.monotonic()
        rows.append((now - start, 'idle', *sample(pid), '', ''))
        if now - finish >= 1:
            break
        time.sleep(.01)
    tail, _ = child.communicate(resume, timeout=10)
    if child.returncode or (cell and json.loads(tail.splitlines()[-1])['status'] != 1):
        raise ValueError((case, engine, tail))
    return rows


def capture(case, engine, args):
    with subprocess.Popen(['taskset', '-c', '2', *args], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0) as child:
        try:
            rows = record(child, case, engine)
        finally:
            if child.poll() is None:
                child.kill()
    print(case, engine, round(rows[-1][0], 2), 's', len(rows), 'records', flush=True)
    return [(case, engine, f'{elapsed:.6f}', *fields) for elapsed, *fields in rows]


def traces(root):
    cell = root / 'zembed/zig-out/bin/zembed-cell'
    for case in rotations:
        with tempfile.TemporaryDirectory(dir=root) as directory:
            script = Path(directory) / 'rotate.js'
            script.write_text("console.log('ready');\n" + workload(case) + 'console.log(count)')
            yield from capture(case, 'zembed', [cell])
            yield from capture(case, 'djs', [root / 'djs/target/release/djs', 'run', '--body', script])
            yield from capture(case, 'ibex', [root / 'ibex/target/release/ibex', 'run',
                                             '--bundler', 'native', script])
            yield from capture(case, 'quickjs', [root / 'qjs/qjs', '-m', script])
    for case in ('soak-counter', 'soak-objects', 'soak-tools'):
        yield from capture(case, 'zembed', [root / 'bench', '--bench', '1', '--zembed', cell,
                                           '--filter', case, '--snap', 'unused'])


if __name__ == '__main__':
    records = list(traces(Path(sys.argv[1]).resolve()))
    with (bench / 'trace.csv').open('w') as file:
        writer = csv.writer(file, lineterminator='\n')
        writer.writerow(['case', 'engine', 'elapsed_s', 'event', 'cpu_s', 'rss_mib',
                         'post_gc_bytes', 'arena_bytes'])
        writer.writerows(records)
