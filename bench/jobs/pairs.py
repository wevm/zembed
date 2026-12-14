"""Rotate cold pipelines or rank the two suites from their raw measurements."""
import hashlib
import json
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import sys


jobs = ['pair', 'dash', 'busybox']
recovery = ['zembed.so', 'zembed.wasm', 'pipeline.mjs']


def measure(command, data):
    with os.fdopen(os.memfd_create('input'), 'w+b') as source, \
            os.fdopen(os.memfd_create('output'), 'w+b') as output:
        source.write(data)
        source.seek(0)
        fd = output.fileno()
        result = subprocess.run(['zig-out/measure', str(fd), *command], stdin=source,
                                capture_output=True, pass_fds=(fd,), check=True, timeout=5)
        wall, user, system, rss, status = map(int, result.stdout.split())
        output.seek(0)
        if status or result.stderr or output.read() != data:
            raise ValueError((command, status, result.stderr))
        return dict(wallMs=wall / 1e6, cpuMs=(user + system) / 1000, peakBytes=rss * 1024)


def collect():
    cpu, = os.sched_getaffinity(0)
    commands = {
        'pair': ['zig-out/pair', 'cat | cat'],
        'dash': ['/bin/dash', 'set -o pipefail; /bin/cat | /bin/cat'],
        'busybox': ['zig-out/sh', 'set -o pipefail; /bin/busybox cat | /bin/busybox cat'],
    }
    binaries = {}
    for name, command in commands.items():
        paths = [command[0]] + (['/bin/cat'] if name == 'dash' else [])
        binaries[name] = {p: dict(size=Path(p).stat().st_size,
                                  sha256=hashlib.sha256(Path(p).read_bytes()).hexdigest())
                          for p in paths}
    for round_id in range(30):
        for n in (1, 4096, 65536):
            data = hashlib.shake_256(bytes([round_id])).digest(n)
            for i in range(3):
                name = jobs[(round_id + i) % 3]
                stats = measure(commands[name], data)
                print(json.dumps(dict(round=round_id, cpu=cpu, name=name, n=n, phase='cold',
                                      binaries=binaries[name], **stats)))


def losses(rows, names):
    print('\n| Paired losses to alternative | CPU | Wall | Peak RSS |')
    print('| --- | ---: | ---: | ---: |')
    for name in names[:-1]:
        first = [r for r in rows if r['name'] == name]
        for other in names[names.index(name) + 1:]:
            second = [r for r in rows if r['name'] == other]
            counts = [sum(a[key] > b[key] for a, b in zip(first, second, strict=True))
                      for key in ('cpuMs', 'wallMs', 'peakBytes')]
            print(f'| {name} vs {other} |', ' | '.join(f'{n}/{len(first)}' for n in counts), '|')


def report(directory):
    durable = directory.name == 'recovery'
    names = recovery if durable else jobs
    widths = [1, 10, 50] if durable else [1, 4096, 65536]
    phases = ['save', 'resume'] if durable else ['cold']
    rows = [json.loads(line) for line in (directory / 'pairs.jsonl').read_text().splitlines()]
    rounds = 30
    if durable:
        host = json.loads((directory / 'pairs.host.json').read_text())
        rounds = host['rounds']
        sizes = {b['name']: b['size'] for b in host['binaries']}
        if not host['affinity'].isdigit() or rounds <= 0 or rounds % 3:
            raise ValueError('Expected balanced rounds on one CPU')
        if any(r['writes'] != r['n'] * {'save': 5, 'resume': 23}[r['phase']] for r in rows):
            raise ValueError('Checkpoint cadence changed')
    else:
        binaries = {r['name']: r['binaries'] for r in rows}
        if any(r['cpu'] != rows[0]['cpu'] or binaries[r['name']] != r['binaries'] for r in rows):
            raise ValueError('CPU or executable changed')
        sizes = {name: sum(b['size'] for b in files.values()) for name, files in binaries.items()}
    expected = [(r, names[(r + i) % 3], n, p) for r in range(rounds)
                for n in widths for i in range(3) for p in phases]
    if [(r['round'], r['name'], r['n'], r['phase']) for r in rows] != expected:
        raise ValueError('Incomplete or misordered rotation')
    print(f'# {directory.name.capitalize()} pipeline medians\n')
    print(f'{rounds} rounds, {len(rows)} checked samples. Columns follow {", ".join(names)}.\n')
    print('Module or executable bytes:', ' / '.join(str(sizes[k]) for k in names))
    print('\n| Lowest median |', ' | '.join(names), '| Ties |\n| --- | ---: | ---: | ---: | ---: |')
    tables = []
    for field, label, scale in [('cpuMs', 'CPU ms', 1), ('wallMs', 'Wall ms', 1),
                                ('peakBytes', 'Peak RSS MiB', 2**20)]:
        counts = [0] * 4
        unit = 'machines' if durable else 'bytes'
        tables.append(f'\n| {label}, {unit} | ' + ' | '.join(names) + ' |')
        tables.append('| --- | ---: | ---: | ---: |')
        for phase in phases:
            for n in widths:
                group = [r for r in rows if r['phase'] == phase and r['n'] == n]
                if any('error' in r or not 0 < r[field] < math.inf for r in group):
                    raise ValueError('Invalid sample')
                values = [median(r[field] for r in group if r['name'] == k) / scale for k in names]
                best = min(values)
                counts[values.index(best) if values.count(best) == 1 else 3] += 1
                cells = [f'**{v:.5f}**' if v == best else f'{v:.5f}' for v in values]
                tables.append(f'| {phase} {n} | ' + ' | '.join(cells) + ' |')
        print('|', label, '|', ' | '.join(map(str, counts)), '|')
    print('\n'.join(tables))
    losses(rows, names)


if __name__ == '__main__':
    if len(sys.argv) == 1:
        collect()
    else:
        report(Path(sys.argv[1]))
