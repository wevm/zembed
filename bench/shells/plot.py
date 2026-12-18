"""Render the shell benchmark's charts and print its median tables from the checked-in CSVs."""

import csv
from collections import defaultdict
from pathlib import Path
from statistics import median
import sys

import matplotlib.pyplot as plt

here = Path(__file__).resolve().parent
charts = here.parent / 'charts'
rows = ['bash', 'dash', 'zembed', 'psh', 'just-bash']
names = {'bash': 'bash 5.3', 'dash': 'dash', 'zembed': 'zembed', 'psh': 'psh',
         'just-bash': 'just-bash'}
colors = {'zembed': '#0062ce', 'psh': '#b94800', 'just-bash': '#7342ad', 'bash': '#007961',
          'dash': '#8a8f98'}
styles = {'native': '-', 'node': '--', 'bun': ':'}
hosts = ['native', 'node', 'bun']


def cases():
    """Each case's fields, in file order, from cases.txt."""
    out = {}
    for block in (here / 'cases.txt').read_text().split('## case: ')[1:]:
        lines = block.splitlines()
        fields = {'name': lines[0]}
        for line in lines[1:]:
            if not line.startswith('## '):
                break
            key, value = line[3:].split(': ', 1)
            fields[key] = value
        out[fields['name']] = fields
    return out


def samples():
    with (here.parent / 'shells.csv').open() as file:
        return list(csv.DictReader(file))


def medians(records):
    """(case, shell, host) -> median of each field over passing runs, or None if any failed."""
    groups = defaultdict(list)
    for row in records:
        groups[row['case'], row['shell'], row['host']].append(row)
    out = {}
    for key, runs in groups.items():
        if any(r['ok'] != '1' for r in runs):
            out[key] = None
            continue
        out[key] = {f: median(float(r[f]) for r in runs)
                    for f in ('wall_ms', 'cpu_ms', 'rss_kib', 'create_ms', 'exec_ms', 'warm_ms')}
        out[key]['runs'] = len(runs)
        # Startup counts the sandbox's creation: the first run's, or the median later run's.
        start = out[key]['create_ms'] + out[key]['exec_ms']
        out[key]['start_ms'] = out[key]['warm_ms'] or start
    return out


def ms(value):
    if value >= 100:
        return f'{value:,.0f}'
    return f'{value:.1f}' if value >= 10 else f'{value:.2f}'


def table(title, info, table_cases, columns, field, unit, scale=1.0):
    """A Markdown table of `field` per case, the lowest value in bold."""
    print(f'\n| {title} ({unit}) | ' + ' | '.join(label for label, _ in columns) + ' |')
    print('| :--- |' + ' ---: |' * len(columns))
    for case in table_cases:
        cells = [info.get((case, s, h), 'absent') for _, (s, h) in columns]
        values = [c[field] * scale for c in cells if isinstance(c, dict)]
        best = min(values) if values else None
        out = []
        for c in cells:
            if c == 'absent':
                out.append('n/a')
            elif c is None:
                out.append('fails')
            else:
                v = ms(c[field] * scale)
                out.append(f'**{v}**' if c[field] * scale == best and len(values) > 1 else v)
        # A pipe in a case title would end its table cell.
        name = table_cases[case].replace('|', '\\|')
        print(f'| {name} | ' + ' | '.join(out) + ' |')


def ranked(info, host, field, file, title):
    """Each shell's medians on one host, sorted from lowest to highest, on a log scale."""
    fig, ax = plt.subplots(figsize=(10, 4.6), layout='constrained')
    for shell in rows:
        values = sorted(v[field] for (c, s, h), v in info.items()
                        if s == shell and h == host and v is not None and v[field] > 0)
        if values:
            ax.plot(range(1, len(values) + 1), values, lw=2.4, color=colors[shell],
                    label=f'{names[shell]} ({len(values)})')
    ax.set_yscale('log')
    ax.set_title(title, loc='left', fontsize=15, weight='bold', pad=15)
    ax.set(xlabel='Cases passed, sorted by median', ylabel='Milliseconds (log)', axisbelow=True)
    ax.spines[:].set_visible(False)
    ax.grid(axis='y', color='#dce2e9')
    ax.legend(frameon=False, loc='upper left')
    fig.savefig(charts / f'{file}.png', dpi=180)
    plt.close(fig)


def traces():
    path = here / 'trace.csv'
    if not path.exists():
        return
    series = defaultdict(list)
    with path.open() as file:
        for row in csv.DictReader(file):
            series[row['case'], row['shell'], row['host']].append(
                (float(row['t_s']), float(row['rss_mib']), float(row['cpu_s'])))
    for case in sorted({c for c, _, _ in series}):
        for index, label, unit in [(1, 'rss', 'Resident memory (MiB)'), (2, 'cpu', 'CPU (s)')]:
            fig, ax = plt.subplots(figsize=(10, 4.6), layout='constrained')
            for (c, shell, host), points in series.items():
                if c != case:
                    continue
                ax.plot([p[0] for p in points], [p[index] for p in points], lw=2,
                        color=colors[shell], ls=styles[host], label=f'{names[shell]} ({host})')
            ax.set_title(f'{case}: {unit.split(" (")[0].lower()} over time', loc='left',
                         fontsize=15, weight='bold', pad=15)
            ax.set(xlabel='Seconds since spawn, one idle second at the end', ylabel=unit,
                   ylim=(0, None), axisbelow=True)
            ax.spines[:].set_visible(False)
            ax.grid(axis='y', color='#dce2e9')
            ax.legend(frameon=False, fontsize=9, ncols=2)
            fig.savefig(charts / f'shells-{case}-{label}.png', dpi=180)
            plt.close(fig)


def headline(info, meta):
    """Per host: cases that matched bash 5.3, and cases where each shell had the lowest median."""
    for host in hosts:
        shells = [s for s in rows if any(h == host and sh == s for _, sh, h in info)]
        if not shells:
            continue
        print(f'\n| {host.capitalize()}, {len(meta)} cases | ' +
              ' | '.join(names[s] for s in shells) + ' |')
        print('| :--- |' + ' ---: |' * len(shells))
        passed = [sum(1 for c in meta if info.get((c, s, host))) for s in shells]
        print('| Matched bash 5.3 | ' + ' | '.join(map(str, passed)) + ' |')
        for field, label in [('exec_ms', 'Lowest script time'), ('wall_ms', 'Lowest wall time'),
                             ('cpu_ms', 'Lowest CPU'), ('rss_kib', 'Lowest peak RSS')]:
            wins = dict.fromkeys(shells, 0)
            for case in meta:
                key = 'start_ms' if field == 'exec_ms' and meta[case]['group'] == 'startup' \
                    else field
                values = {s: info[case, s, host][key] for s in shells
                          if info.get((case, s, host))}
                if len(values) > 1:
                    wins[min(values, key=values.get)] += 1
            print(f'| {label} | ' + ' | '.join(str(wins[s]) for s in shells) + ' |')


def main():
    info = medians(samples())
    meta = cases()
    present = {(s, h) for _, s, h in info}
    columns = [(f'{names[s]} ({h})' if h != 'native' else names[s], (s, h))
               for h in hosts for s in rows if (s, h) in present]
    ranked(info, 'native', 'exec_ms', 'shells-native', 'Native: script time per case')
    ranked(info, 'node', 'exec_ms', 'shells-node', 'Node.js: script time per case')
    traces()
    print('# Shell benchmark medians')
    headline(info, meta)
    print()
    print('Script time excludes process start and sandbox creation, except on native bash,')
    print('dash and psh, which run each script as a process. `fails` marks a result that')
    print('differs from bash 5.3 or a run over 60 s. `n/a` marks a shell without the syntax.')
    groups = defaultdict(dict)
    for name, fields in meta.items():
        groups[fields['group']][name] = fields['title']
    for group, table_cases in groups.items():
        print(f'\n## {group.capitalize()}')
        if group == 'startup':
            table('Creation and script', info, table_cases, columns, 'start_ms', 'ms')
        table('Script', info, table_cases, columns, 'exec_ms', 'ms')
        table('Process wall', info, table_cases, columns, 'wall_ms', 'ms')
        table('Process CPU', info, table_cases, columns, 'cpu_ms', 'ms')
        table('Peak RSS', info, table_cases, columns, 'rss_kib', 'MiB', 1 / 1024)


if __name__ == '__main__':
    sys.exit(main())
