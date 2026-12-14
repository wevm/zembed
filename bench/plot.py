"""Render comparable series on shared axes and print the uninstrumented medians."""

import csv
from itertools import groupby
from pathlib import Path
from statistics import median

import matplotlib.pyplot as plt


colors = {'zembed': '#0062ce', 'djs': '#b94800', 'Ibex': '#7342ad', 'QuickJS': '#007961'}
sizes = {'memory-live': 'Live objects', 'memory-u8': 'Buffer size (MiB)',
         'app-shapes': 'Object shapes'}
charts = Path(__file__).with_name('charts')


def read(name):
    with Path(__file__).with_name(name).open() as file:
        return list(csv.DictReader(file))


def chart(file, title, xlabel, ylabel, series, *, ticks=None):
    fig, ax = plt.subplots(figsize=(10, 4.6), layout='constrained')
    for (name, points), color in zip(series.items(), colors.values()):
        ax.plot(*zip(*points), lw=2.4, color=color, marker='o' if ticks == 'points' else None,
                label=name)
    if ticks:
        values = [x for x, _ in next(iter(series.values()))] if ticks == 'points' else ticks
        ax.set_xticks(values, [f'{x:,}' for x in values])
    ax.set_title(title, loc='left', fontsize=15, weight='bold', pad=15)
    ax.set(xlabel=xlabel, ylabel=ylabel, ylim=(0, None), axisbelow=True)
    ax.set_xlim(0, ax.dataLim.xmax * 1.17)
    ax.spines[:].set_visible(False)
    ax.grid(axis='y', color='#dce2e9')

    # Separate close labels without moving the measurements they name.
    previous = []
    for line in sorted(ax.lines, key=lambda line: line.get_ydata()[-1]):
        x, y = line.get_xydata()[-1]
        nearby = [v for u, v in previous if abs(u - x) < ax.dataLim.xmax * .14]
        label_y = max(y, max(nearby, default=-1) + ax.get_ylim()[1] * .065) if nearby else y
        previous.append((x, label_y))
        ax.annotate(line.get_label(), (x, label_y), xytext=(7, 0), textcoords='offset points',
                    va='center', weight='bold', fontsize=12, color=line.get_color(),
                    bbox=dict(facecolor='white', edgecolor='none', pad=1))
    fig.savefig(charts / f'{file}.png', dpi=180)
    plt.close(fig)


def medians(records):
    samples = [row for row in records
               if row['wall_ms'] and not row['case'].startswith(('snapshot-', 'session-', 'soak-'))]
    print('# Median results by script at `780eaa2`\n')
    print('Twelve [runs](samples.csv) per engine. Bold marks the lowest median.')
    print('Each line ranks one engine’s medians independently. Compare the same script by row.')
    for field, label in [('cpu_ms', 'CPU (ms)'), ('peak_mib', 'Peak RSS (MiB)'),
                         ('wall_ms', 'Elapsed time (ms)')]:
        print(f'\n## {label}\n\n![Median {label} across 29 scripts](charts/{field}.png)\n')
        print(' · '.join(f'[{name}](charts/{key}-{field}.png)' for key, name in sizes.items()))
        print('\n| Script | zembed | djs | Ibex | QuickJS |')
        print('| --- | ---: | ---: | ---: | ---: |')
        results = {name: {} for name in colors}
        for case in dict.fromkeys(row['case'] for row in samples):
            rows = [row for row in samples if row['case'] == case]
            values = []
            for engine in colors:
                group = [row for row in rows if row['engine'] == engine.lower()]
                if sorted(int(row['round']) for row in group) != list(range(1, 13)):
                    raise ValueError(f'Missing or duplicate round: {case}, {engine}')
                results[engine][case] = median(float(row[field]) for row in group)
                values.append(results[engine][case])
            cells = [f'**{v:.3f}**' if v == min(values) else f'{v:.3f}' for v in values]
            print(f'| {case} | ' + ' | '.join(cells) + ' |')
        chart(field, f'{label} · 29 scripts', 'Script rank within each engine (lowest first)',
              label, {name: list(enumerate(sorted(data.values()), 1))
                      for name, data in results.items()}, ticks=[1, 5, 10, 15, 20, 25, 29])
        for key, axis in sizes.items():
            series = {}
            for name, data in results.items():
                series[name] = sorted((int(case.split('-')[-1].removesuffix('MiB')), v)
                                      for case, v in data.items() if case.startswith(key + '-'))
            chart(f'{key}-{field}', f'{axis} · {label}', axis, label, series,
                  ticks='points')


def timeline(traces, file, title, cases, field='rss_mib'):
    series = {}
    for name, (case, engine) in cases.items():
        rows = [r for r in traces if r['case'] == case and r['engine'] == engine]
        idle = next(i for i, r in enumerate(rows) if r['event'] == 'idle')
        end = float(rows[-1]['elapsed_s'])
        if end - float(rows[idle]['elapsed_s']) < .999 or any(
            r['event'] != 'idle' for r in rows[idle:]
        ):
            raise ValueError(f'Incomplete idle interval: {name}')

        # Shorter bins preserve the object collector's sawtooth.
        frequency = 20 if case == 'batches' else 5
        samples = (r for r in rows if r[field])
        points = []
        for _, group in groupby(samples, lambda r: (r['event'], int(float(r['elapsed_s']) * frequency))):
            times, values = zip(*[(float(r['elapsed_s']), float(r[field])) for r in group])
            points.append((median(times), median(values)))
        series[name] = points
    unit = 'Resident memory (MiB)' if field == 'rss_mib' else 'Cumulative CPU (s)'
    chart(file, title, 'Elapsed time (s)', unit, series)


def snapshots(records):
    for action in ('write', 'thaw'):
        series = {}
        for engine in ('zembed', 'djs'):
            rows = [r for r in records if r['case'] == f'snapshot-{action}' and r['engine'] == engine]
            series[engine] = [(int(r['round']), float(r['wall_ms'])) for r in rows]
        chart(f'snapshot-{action}', f'Snapshot {action} · 20,000 live objects', 'Run number',
              'Elapsed time (ms)', series, ticks='points')


def heaps():
    rows = read('heaps.csv')
    limits = sorted({int(r['heap_mib']) for r in rows})
    for field, label in [('cpu_ms', 'CPU (ms)'), ('peak_mib', 'Peak RSS (MiB)')]:
        series = {'Objects': [], 'Buffers': []}
        for name, case in [('Objects', 'stream-batches'), ('Buffers', 'stream-pages')]:
            for limit in limits:
                group = [r for r in rows if r['case'] == case and int(r['heap_mib']) == limit]
                if len(group) != 8:
                    raise ValueError(f'Expected eight runs: {case}, {limit}')
                ok = all(r['status'] == 'ok' for r in group)
                value = median(float(r[field]) for r in group) if ok else float('nan')
                series[name].append((limit, value))
        chart(f'heap-{field}', f'zembed · {label} by heap limit', 'Heap limit (MiB)',
              label, series, ticks='points')


if __name__ == '__main__':
    charts.mkdir(exist_ok=True)
    records = read('samples.csv')
    medians(records)
    snapshots(records)
    heaps()
    traces = read('trace.csv')
    for case, title in [('pages', 'Buffer rotation · 9,216 buffers, 1–8 MiB each'),
                        ('batches', 'Object rotation · 51.2 million objects')]:
        engines = {name: (case, name.lower()) for name in colors}
        timeline(traces, case, title, engines)
        timeline(traces, case + '-cpu', title, engines, 'cpu_s')
    sessions = {'Counter': ('soak-counter', 'zembed'), 'Objects': ('soak-objects', 'zembed'),
                'Tools': ('soak-tools', 'zembed')}
    timeline(traces, 'sessions-rss', 'zembed · session memory', sessions)
    timeline(traces, 'sessions-cpu', 'zembed · session CPU', sessions, 'cpu_s')
