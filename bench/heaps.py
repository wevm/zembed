"""Compare the same checked workloads at each zembed heap limit."""

import csv
from pathlib import Path
from statistics import median


def load(name):
    with Path(__file__).with_name(name).open() as file:
        return list(csv.DictReader(file))


def report():
    cases = dict.fromkeys(row['case'] for row in load('samples.csv') + load('soak.csv')
                          if not row['case'].startswith('snapshot-'))
    groups = {}
    for row in load('heaps.csv'):
        key = row['case'], int(row['heap_mib'])
        groups.setdefault(key, []).append(row)
    limits = sorted({limit for _, limit in groups})
    if len(limits) != 8 or len(groups) != len(cases) * len(limits):
        raise ValueError('Incomplete heap sweep')

    print('# zembed heap limits at `780eaa2`\n')
    print('Medians of eight runs per workload and heap limit. The default is 64 MiB.')
    print('OOM means all eight runs exhausted the heap.\n')
    print('[Raw samples](heaps.csv) · [Reproduce](METHOD.md#compare-heap-limits)\n')
    print('| Heap (MiB) | Passed | Buffer rotation RSS (MiB) | Buffer CPU (ms) | '
          'Object rotation RSS (MiB) | Object CPU (ms) |')
    print('| ---: | ---: | ---: | ---: | ---: | ---: |')
    for limit in limits:
        passed = sum(all(r['status'] == 'ok' for r in groups[case, limit]) for case in cases)
        cells = [str(limit), f'{passed}/{len(cases)}']
        for case in ('stream-pages', 'stream-batches'):
            cells.extend(value(groups[case, limit], field) for field in ('peak_mib', 'cpu_ms'))
        print('| ' + ' | '.join(cells) + ' |')
    print('\nColumn headings below show the heap limit in MiB.')
    for field, title in [('peak_mib', 'Peak RSS (MiB)'), ('cpu_ms', 'CPU (ms)')]:
        print(f'\n## {title}\n')
        print('| Workload | ' + ' | '.join(map(str, limits)) + ' |')
        print('| :--- |' + ' ---: |' * len(limits))
        for case in cases:
            cells = [value(groups[case, limit], field) for limit in limits]
            print(f'| {case} | ' + ' | '.join(cells) + ' |')


def value(group, field):
    if sorted(int(r['round']) for r in group) != list(range(1, 9)):
        raise ValueError(f'Missing or duplicate round: {group[0]}')
    status = {r['status'] for r in group}
    if status == {'oom'}:
        return 'OOM'
    if status != {'ok'}:
        raise ValueError(f'Inconsistent result: {group[0]}')
    return f'{median(float(r[field]) for r in group):.2f}'


if __name__ == '__main__':
    report()
