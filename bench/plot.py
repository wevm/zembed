"""Render the Linux traces and print medians from the uninstrumented runs."""

import csv
from pathlib import Path
from statistics import median

import matplotlib.pyplot as plt


def read(name):
    with Path(__file__).with_name(name).open() as file:
        return list(csv.DictReader(file))


def medians():
    samples = [row for row in read('samples.csv') if row['wall_ms']]
    print('# Median results by script\n')
    print('Nine [runs](samples.csv) per engine. Bold marks the lowest median.')
    for field, label in [('cpu_ms', 'CPU (ms)'), ('peak_mib', 'Peak RSS (MiB)'),
                         ('wall_ms', 'Elapsed time (ms)')]:
        print(f'\n## {label}\n\n| Script | zembed | djs | QuickJS |\n| --- | ---: | ---: | ---: |')
        for case in dict.fromkeys(row['case'] for row in samples):
            rows = [row for row in samples if row['case'] == case]
            values = []
            for engine in ['zembed', 'djs', 'quickjs']:
                group = [row for row in rows if row['engine'] == engine]
                if sorted(int(row['round']) for row in group) != list(range(1, 10)):
                    raise ValueError(f'Missing or duplicate round: {case}, {engine}')
                values.append(median(float(row[field]) for row in group))
            cells = [f'**{v:.3f}**' if v == min(values) else f'{v:.3f}' for v in values]
            print(f'| {case} | ' + ' | '.join(cells) + ' |')


def plot(traces, sessions):
    fig, axes = plt.subplots(1, 2, figsize=(11, 4.2))
    fig.subplots_adjust(left=.085, right=.98, bottom=.19, top=.77, wspace=.26)
    colors = ['#0067b5', '#c94a0a', '#007964']
    styles = ['-', '--', '-.']
    if sessions:
        labels = ['50,000 counter cells', '1,000 object cells', '1,000 tool cells']
        titles = ['Process CPU', 'Resident memory']
        cases = ['soak-counter', 'soak-objects', 'soak-tools']
    else:
        labels = ['zembed', 'djs', 'QuickJS']
        titles = ['800,000 labeled objects', '64 buffers, 1 to 8 MiB each']
    for panel, ax in enumerate(axes):
        cpu = sessions and panel == 0
        for i, label in enumerate(labels):
            case = cases[i] if sessions else ['stream-batches', 'stream-pages'][panel]
            engine = 'zembed' if sessions else label.lower()
            rows = [r for r in traces if r['case'] == case and r['engine'] == engine]
            x = [float(r['elapsed_s']) * (1 if sessions else 1000) for r in rows]
            y = [float(r['cpu_s' if cpu else 'rss_mib']) for r in rows]
            ax.plot(x, y, styles[i], color=colors[i], label=label, linewidth=2)
            ax.scatter(x[-1], y[-1], color=colors[i], s=26, zorder=4)
        ax.set_title(titles[panel], loc='left', fontsize=13, weight='bold', pad=10)
        ax.set_xlabel('Elapsed time (s)' if sessions else 'Elapsed time (ms)')
        ax.set_ylabel('Cumulative CPU (s)' if cpu else 'RSS (MiB)')
        ax.set(xlim=(0, None), ylim=(0, None), axisbelow=True)
        ax.spines[:].set_visible(False)
        ax.grid(color='#dce2e9')
    fig.legend(*axes[0].get_legend_handles_labels(), loc='upper center', ncol=3,
               frameon=False, fontsize=12, handlelength=3)
    fig.savefig(Path(__file__).with_name('sessions.png' if sessions else 'streams.png'), dpi=180)


if __name__ == '__main__':
    medians()
    traces = read('trace.csv')
    plot(traces, sessions=False)
    plot(traces, sessions=True)
