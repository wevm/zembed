"""Validate all trials and report nearest ranks 10 and 19 of 20."""
import argparse
import csv
import itertools
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--uphill', action='store_true')
args = parser.parse_args()
rows = list(csv.DictReader(sys.stdin))
if len(rows) != 480:
    raise ValueError('Expected 480 phase samples')

if not args.uphill:
    print('# Native 4 KiB edit on Nanocode MemStore\n')
    print('Each pair shows p50/p95. Times use µs per operation. Peak and journal cover all owners.')
    print('The [method](README.md) describes the different durability guarantees.\n')
    print('| Phase | Owners | Worker | Wall | CPU | Peak KiB | Journal B | Conflicts |')
    print('|---|---:|---|---:|---:|---:|---:|---:|')

sizes = {}
for phase, n, worker in itertools.product(
    ('cold', 'warm', 'resume', 'stale'), (1, 10, 50), ('direct', 'mounted')
):
    group = [row for row in rows if row['worker'] == worker and row['phase'] == phase
             and int(row['owners']) == n]
    if sorted(int(row['trial']) for row in group) != list(range(20)):
        raise ValueError('Missing or duplicate trial')
    retained = int(group[0]['journal_bytes'])
    conflicts = n if phase == 'stale' else 0
    for row in group:
        size = int(row['size_bytes'])
        if size != sizes.setdefault(worker, size) or int(row['conflicts']) != conflicts:
            raise ValueError(row)
        if int(row['journal_bytes']) != retained or (retained > 0) != (worker == 'mounted'):
            raise ValueError(row)
    count = n * (4 if phase == 'warm' else 1)
    key = f'{worker}: nanocode-{phase}-{n}'
    fields = []
    for name, column in [('wall', 'wall_ns'), ('cpu', 'cpu_ns'), ('rss', 'rss_bytes')]:
        values = sorted(int(row[column]) for row in group)
        if values[0] <= 0:
            raise ValueError(column)
        pair = []
        for rank, p in ((10, 50), (19, 95)):
            value = values[rank - 1]
            if name == 'rss':
                pair.append(str(value // 1024))
                metric = f'{value}B'
            else:
                pair.append(f'{value / count / 1000:.2f}')
                metric = f'{value / 1e6:.6f}ms'
            if args.uphill:
                print(f'{key}-{name}-p{p} {metric}')
        fields.append('/'.join(pair))
    if args.uphill:
        print(f'{key}-journal {retained}B')
    else:
        print(f'| {phase} | {n} | {worker} |', ' | '.join(fields), f'| {retained} | {conflicts} |')
for worker, size in sizes.items():
    if args.uphill:
        print(f'{worker}: nanocode-size {size}B')
    else:
        print(f'\nThe {worker} executable occupies {size:,} bytes.')
