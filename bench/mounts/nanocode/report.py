"""Validate all trials and report nearest ranks 10 and 19 of 20."""
import argparse
import csv
import itertools
import sys

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--uphill', action='store_true')
args = parser.parse_args()
rows = list(csv.DictReader(sys.stdin))
phases = ('cold', 'warm', 'read', 'resume', 'stale')
workers = ('direct', 'mounted')
expected = [(str(t), str(n), worker, phase)
            for t in range(20) for n in (1, 10, 50)
            for worker in (workers if t % 2 == 0 else reversed(workers)) for phase in phases]
if [(r['trial'], r['owners'], r['worker'], r['phase']) for r in rows] != expected:
    raise ValueError('Expected 20 alternating pairs at each width, in phase order')

if not args.uphill:
    print('# Native 4 KiB operations on Nanocode MemStore\n')
    print('Each pair shows p50/p95. Times use µs per operation. Peak and journal cover all owners.')
    print('The [method](README.md) describes the different durability guarantees.\n')
    print('| Phase | Owners | Worker | Wall | CPU | Peak KiB | Journal B | Conflicts |')
    print('|---|---:|---|---:|---:|---:|---:|---:|')

sizes = {}
medians = {}
for phase, n, worker in itertools.product(phases, (1, 10, 50), workers):
    group = [row for row in rows if row['worker'] == worker and row['phase'] == phase
             and int(row['owners']) == n]
    retained = int(group[0]['journal_bytes'])
    conflicts = n if phase == 'stale' else 0
    for row in group:
        size = int(row['size_bytes'])
        if size <= 0 or size != sizes.setdefault(worker, size) or int(row['conflicts']) != conflicts:
            raise ValueError(row)
        if int(row['journal_bytes']) != retained or (retained > 0) != (worker == 'mounted'):
            raise ValueError(row)
    count = n * (4 if phase in ('warm', 'read') else 1)
    key = f'{worker}: nanocode-{phase}-{n}'
    fields = []
    for name, column in [('wall', 'wall_ns'), ('cpu', 'cpu_ns'), ('rss', 'rss_bytes')]:
        values = sorted(int(row[column]) for row in group)
        if values[0] <= 0:
            raise ValueError(column)
        if (name == 'rss' and phase == 'read') or (name != 'rss' and phase != 'resume'):
            label = 'fleet' if name == 'rss' else phase
            medians.setdefault(name, {}).setdefault(f'{label}-{n}', []).append(values[9])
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

if not args.uphill:
    medians['size'] = {'executable': list(sizes.values())}
    print('\nCount each phase and width once. Exclude unlike resume operations.')
    print('Count peak RSS through read once per width and size once per binary pair.\n')
    print('| Lowest p50 | Mounted | Direct Nanocode | Ties | Mounted losses |')
    print('|---|---:|---:|---:|---|')
    for metric, programs in medians.items():
        losses = [p for p, (d, m) in programs.items() if d < m]
        wins = sum(m < d for d, m in programs.values())
        ties = len(programs) - wins - len(losses)
        print(f'| {metric} | {wins} | {len(losses)} | {ties} | {", ".join(losses) or "none"} |')
