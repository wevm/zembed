"""Check the alternating publication series and compare nearest ranks 11 and 20."""
import csv
import sys

rows = csv.DictReader(sys.stdin)
subjects = ('sqlite', 'zembed')
sizes = {}
scores = {name: [] for name in ('Wall', 'CPU', 'Peak RSS', 'Size')}
print('# Private file publication on 4 KiB values\n')
print('Each cell shows p50/p95. Cold covers the fleet. Warm covers one publication.\n')
print('| Sessions | Subject | Cold wall ns | Cold CPU ns | Warm wall ns | Warm CPU ns | Peak KiB |')
print('|---:|---|---:|---:|---:|---:|---:|')
for n in (1, 10, 50):
    samples = {s: [] for s in subjects}
    for pair in range(1, 22):
        for subject in (subjects if pair % 2 else reversed(subjects)):
            row = next(rows)
            if (int(row['sessions']), int(row['pair']), row['subject']) != (n, pair, subject):
                raise ValueError(row)
            size = int(row['size_bytes'])
            count = int(row['warm_count'])
            if size <= 0 or size != sizes.setdefault(subject, size) or count != 64 * n:
                raise ValueError(row)
            values = (int(row['cold_ns']), int(row['cold_cpu_ns']), int(row['warm_ns']),
                      int(row['warm_cpu_ns']), int(row['peak_kib']))
            if min(values) <= 0:
                raise ValueError(row)
            samples[subject].append(values)
    columns = {s: list(zip(*samples[s])) for s in subjects}
    for subject in subjects:
        cells = []
        for values, divisor in zip(columns[subject], (1, 1, count, count, 1), strict=True):
            ordered = sorted(values)
            cells.append('/'.join(f'{ordered[i] // divisor:,}' for i in (10, 19)))
        print(f'| {n} | {subject} |', ' | '.join(cells), '|')
    for i, metric in enumerate(('Wall', 'CPU', 'Wall', 'CPU', 'Peak RSS')):
        program = ('cold', 'cold', 'warm', 'warm', 'fleet')[i]
        reference, sdk = (columns[s][i] for s in subjects)
        losses = sum(a < b for a, b in zip(reference, sdk, strict=True))
        scores[metric].append((f'{program}-{n}', sorted(reference)[10], sorted(sdk)[10], losses))
if next(rows, None) is not None:
    raise ValueError('Extra sample')

print(f'\nExecutable bytes: SQLite {sizes["sqlite"]:,}, SDK {sizes["zembed"]:,}.\n')
scores['Size'].append(('executable', sizes['sqlite'], sizes['zembed'], 0))
print('Compare raw totals before rounding. Count RSS once per fleet and size once overall.\n')
print('| Lowest p50 | SDK | SQLite | Ties | SDK median losses | SDK pair losses |')
print('|---|---:|---:|---:|---|---:|')
for metric, cases in scores.items():
    wins = sum(b < a for _, a, b, _ in cases)
    losses = [name for name, a, b, _ in cases if a < b]
    ties = len(cases) - wins - len(losses)
    total = sum(case[3] for case in cases)
    pairs = 'n/a' if metric == 'Size' else f'{total}/{21 * len(cases)}'
    print(f'| {metric} | {wins} | {len(losses)} | {ties} | {", ".join(losses) or "none"} | {pairs} |')
