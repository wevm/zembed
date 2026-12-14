"""Render the rotated process samples without timing any commands."""
from collections import defaultdict
import csv
import shlex
from statistics import median
import sys

from programs import busy, cases, extra


metrics = ('cpu_ns', 'wall_ns', 'rss_kib', 'bytes')
facts = {'hostname', 'id', 'nproc', 'uname', 'which', 'whoami'}
commands = {name: shlex.join([name, *args]) for name, args, _ in cases()}
commands.update({name: shlex.join([name, *host[1:]]) if name in facts else
                 shlex.join([name, *args]) for name, args, _, host in extra.cases()})


def load():
    samples = defaultdict(lambda: defaultdict(list))
    cores = set()
    for row in csv.DictReader(sys.stdin):
        cores.add(row['core'])
        name, subject = row['name'], row['subject']
        order = ['host', 'busybox', 'zembed'] if name in busy else ['host', 'zembed']
        order.append('standard')
        batch = samples[name][subject]
        turn = int(row['round'])
        if len(batch) != turn or int(row['slot']) != (order.index(subject) - turn) % len(order):
            raise ValueError(('rotation', row))
        if min(int(row[m]) for m in (*metrics, 'minor_faults')) <= 0:
            raise ValueError(row)
        batch.append(row)
    if samples.keys() != commands.keys() or len(cores) != 1:
        raise ValueError('incomplete matrix or mixed CPUs')
    for name, group in samples.items():
        if len(group) != 3 + (name in busy) or any(len(b) != 12 for b in group.values()):
            raise ValueError(('missing samples', name))
    return samples


def table(samples, names, title):
    print(f'## {title}\n')
    winners = defaultdict(list)
    lines = []
    for name in sorted(names):
        group = samples[name]
        values = {s: [median(int(row[m]) for row in batch) for m in metrics]
                  for s, batch in group.items() if s != 'standard'}
        if name not in facts:
            for subject in values.keys() - {'zembed'}:
                winners[subject].append([a - b for a, b in zip(values['zembed'], values[subject])])
        best = [min(column) for column in zip(*values.values())]
        for subject in ('zembed', 'host', 'busybox'):
            if subject not in group:
                continue
            row = group[subject][0]
            label = row['executable'] if subject == 'host' else subject
            cells = []
            for i, value in enumerate(values[subject]):
                text = f'{value / 1000:.1f}' if i < 2 else f'{value:,.0f}'
                cells.append(f'**{text}**' if name not in facts and value == best[i] else text)
            lines.append(f'| `{commands[name]}` | {label} | ' + ' | '.join(cells) + ' |')
    if winners:
        print('| Zembed wins / losses / ties | CPU | Wall | Peak RSS | File bytes |')
        print('| --- | ---: | ---: | ---: | ---: |')
    for subject, outcomes in sorted(winners.items()):
        label = 'BusyBox' if subject == 'busybox' else 'Host commands'
        counts = []
        for column in zip(*outcomes):
            wins = sum(v < 0 for v in column)
            losses = sum(v > 0 for v in column)
            counts.append(f'{wins}/{losses}/{column.count(0)}')
        print(f'| {label} | ' + ' | '.join(counts) + ' |')
    print('\n| Workload | Program | CPU µs | Wall µs | Peak KiB | File bytes |')
    print('| --- | --- | ---: | ---: | ---: | ---: |')
    print('\n'.join(lines))


samples = load()
print('# Standalone utilities\n')
print('Each row reports the median of 12 fresh processes. Bold marks the lowest value per')
print('workload, including ties. Small gaps can reflect noise. File bytes count only the')
print('entry file, even for scripts. [Method and workload definitions](README.md#fresh-processes).\n')
jobs = {name for name, group in samples.items() if group['zembed'][0]['kind'] == 'job'}
table(samples, jobs, 'Direct jobs')
print()
table(samples, samples.keys() - jobs - facts, 'Library calls outside the job registry')
print()
table(samples, facts, 'Supplied facts versus host discovery (unequal work)')
print('\n## Entrypoint control\n')
print('Standard uses `std.process.Init`. The last pair takes the median of the job medians.\n')
print('| Job | Entry | CPU µs | Wall µs | Peak KiB | File bytes | Minor faults |')
print('| --- | --- | ---: | ---: | ---: | ---: | ---: |')
for label in ('true', 'cat', 'sort', 'All jobs'):
    for subject in ('zembed', 'standard'):
        names = jobs if label == 'All jobs' else [label]
        batches = [samples[name][subject] for name in names]
        values = [median(median(int(row[m]) for row in batch) for batch in batches)
                  for m in (*metrics, 'minor_faults')]
        cells = [f'{v / 1000:.1f}' if i < 2 else f'{v:,g}' for i, v in enumerate(values)]
        print(f'| {label} | {subject} | ' + ' | '.join(cells) + ' |')
