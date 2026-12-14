"""Read the worker CSV on stdin. Emit a Markdown table or Uphill input lines."""
import argparse
import csv
import itertools
import math
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--uphill', action='store_true')
args = parser.parse_args()
groups = {}
sizes = {}
for row in csv.DictReader(sys.stdin):
    host, mode = row['host'], row['mode']
    n, ops = int(row['sessions']), int(row['ops'])
    phase = 'cold' if ops == 3 * n else 'warm'
    if ops not in (3 * n, 600000) or int(row['sum']) != (125 + n) * ops // 6:
        raise ValueError(row)
    size = int(row['size_bytes'])
    if sizes.setdefault((host, mode), size) != size:
        raise ValueError('Build changed during sampling')
    groups.setdefault((host, phase, n, mode), []).append(row)

if not args.uphill:
    print('# Mount admission on Linux x86-64\n')
    print('Each pair shows p50/p95. Cold uses µs per process. Warm uses ns per operation.')
    print('The [method](README.md) describes inputs, controls and limits.\n')
    print('| Host | Phase | Sessions | Worker | Wall | CPU | Peak KiB | Bytes |')
    print('|---|---|---:|---|---:|---:|---:|---:|')
for key in itertools.product(
    ('native', 'wasm'), ('cold', 'warm'), (1, 10, 50), ('direct', 'guard')
):
    host, phase, n, mode = key
    rows = groups[key]
    if sorted(int(row['trial']) for row in rows) != list(range(30)):
        raise ValueError(f'Incomplete trials for {key}')
    fields = []
    for name, column in [('wall', 'wall_ns'), ('cpu', 'cpu_ns'), ('rss', 'rss_bytes')]:
        values = sorted(int(row[column]) for row in rows)
        if values[0] <= 0:
            raise ValueError((key, column, values))
        pair = []
        for p in (50, 95):
            value = values[math.ceil(len(values) * p / 100) - 1]
            if name == 'rss':
                pair.append(str(value // 1024))
                metric = f'{value}B'
            else:
                divisor = 1000 if phase == 'cold' else int(rows[0]['ops'])
                pair.append(f'{value / divisor:.2f}')
                metric = f'{value / 1e6:.6f}ms'
            if args.uphill:
                print(f'{mode}: mount-{host}-{phase}-{n}-{name}-p{p} {metric}')
        fields.append('/'.join(pair))
    if not args.uphill:
        print(f'| {host}', phase, n, mode, *fields, sizes[host, mode], sep=' | ', end=' |\n')
if args.uphill:
    for (host, mode), size in sorted(sizes.items()):
        print(f'{mode}: mount-{host}-size {size}B')
