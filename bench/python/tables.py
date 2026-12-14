"""Rebuild the three program reports from Linux driver samples, without any executables."""
import csv
import gzip
import hashlib
import json
from collections import defaultdict
from pathlib import Path
from statistics import median

bench = Path(__file__).resolve().parents[1]
metrics = ('CPU', 'Wall', 'RSS')


def table(header, rows):
    lines = [header, ['---'] + ['---:'] * (len(header) - 1), *rows]
    return '\n'.join('| ' + ' | '.join(map(str, row)) + ' |' for row in lines)


def report(folder, subjects, sizes, sections, rounds):
    titles = {'shell': 'Shell', 'python': 'Python', 'pylib': 'Python libraries'}
    parts = [f'# {titles[folder]} at `7c616a0`',
             '[Driver and raw data](README.md) · [Reproduce](../python/reproduce.md)',
             'Each cell shows median **CPU ms / wall ms / peak RSS KiB** for the entire batch. '
             f'Each median covers {rounds} rounds on CPU 2. Lower wins. '
             'Counts use unrounded values. Small leads can reflect noise.',
             table(['Artifact', 'Bytes'], [(name, f'{int(n):,}') for name, n in sizes])]
    for heading, note, samples, ranked in sections:
        parts.extend(['## ' + heading, note])
        rows = []
        totals = defaultdict(list)
        for (name, count), group in sorted(samples.items()):
            cells = []
            for subject in subjects:
                series = group[subject]
                if sorted(series) != list(range(1, rounds + 1)):
                    raise ValueError((name, count, subject, 'missing round'))
                values = tuple(map(median, zip(*series.values())))
                totals[subject].append(values)
                cpu_us, wall_ns, rss = values
                cells.append(f'{cpu_us / 1000:.3f} / {wall_ns / 1e6:.3f} / {rss:,g}')
            rows.append([name, count, *cells])
        parts.append(table(['Program', 'N', *subjects], rows))
        if ranked:
            parts.append('Wins / losses / ties against each reference across the rows above.')
            parts.append(scores(totals))
        if heading in ('Scripts', 'Workspace', 'CLI'):
            parts.append('Median additional CPU µs per copy: paired batch minus single, '
                         'divided by extra copies. Negative estimates reflect noise.')
            parts.append(increments(samples, subjects))
    (bench / folder / 'programs.md').write_text('\n\n'.join(parts) + '\n')


def increments(samples, subjects):
    rows = []
    for (name, count), group in sorted(samples.items()):
        if count == 1 or count < max(n for case, n in samples if case == name):
            continue
        row = [name, count]
        for subject in subjects:
            single = samples[name, 1][subject]
            delta = median(batch[0] - single[i][0] for i, batch in group[subject].items())
            row.append(f'{delta / (count - 1):.3f}')
        rows.append(row)
    return table(['Program', 'N', *subjects], rows)


def scores(totals):
    rows = []
    for subject in ('zembed', 'wasm'):
        if subject not in totals:
            continue
        for name in totals.keys() - {'zembed', 'wasm'}:
            row = [f'{subject} vs {name}']
            for i in range(3):
                diffs = [a[i] - b[i] for a, b in zip(totals[subject], totals[name], strict=True)]
                row.append(f'{sum(d < 0 for d in diffs)} / {sum(d > 0 for d in diffs)} / '
                           f'{diffs.count(0)}')
            rows.append(row)
    return table(['Pair', *metrics], sorted(rows))


def record(samples, key, subject, index, values):
    series = samples.setdefault(key, {}).setdefault(subject, {})
    if index in series or min(values) <= 0:
        raise ValueError((key, subject, index, values))
    series[index] = values


def shell():
    serial, workspace, fleet, errors = {}, {}, {}, {}
    binaries = None
    for source in ('serial', 'workspace'):
        with gzip.open(bench / 'shell' / f'{source}-7c616a0.jsonl.gz') as stream:
            meta = json.loads(next(stream))
            if meta['core'] != 2 or (binaries and binaries != meta['binaries']):
                raise ValueError(source)
            binaries = meta['binaries']
            for line in stream:
                r = json.loads(line)
                if r['errors']:
                    raise ValueError(r)
                if not r['round'] or r['case'] == 'unsupported':
                    continue
                name = r['case']
                group = workspace if source == 'workspace' else serial
                if name == 'fleet':
                    group = fleet
                if name in ('syntax', 'failure'):
                    group = errors
                    name = source + '-' + name
                record(group, (name, r['n']), r['shell'], r['round'],
                       (r['user_us'] + r['system_us'], r['wall_ns'], r['rss_kib']))
    if (len(serial), len(workspace), len(fleet), len(errors)) != (15, 12, 3, 5):
        raise ValueError('Incomplete shell workload set')
    report('shell', ['zembed', 'bash', 'dash', 'psh'],
           [(k, v['bytes']) for k, v in binaries.items()], [
               ('Scripts', 'N copies per process. Time includes external utilities.', serial, True),
               ('Workspace', 'Readback checks visible effects, not persistence.', workspace, True),
               ('Pipeline fleet', 'N processes share one CPU. Wall starts at gate release. '
                'CPU sums children. RSS takes the largest child peak.', fleet, True),
               ('Expected errors', 'Syntax diagnostics differ. Only the final exit status counts. '
                'The probe alone runs `unsupported`, outside these tables.', errors, False),
           ], 31)


def python():
    cli, files = {}, {}
    root = bench / 'python'
    for source, group in [('cli', cli), ('files', files)]:
        with (root / f'{source}-7c616a0.csv').open() as stream:
            for r in csv.DictReader(stream):
                if r['ok'] != 'true':
                    raise ValueError(r)
                record(group, (r['case'], int(r['count'])), r['engine'], int(r['round']),
                       (int(r['cpu_us']), int(r['wall_ns']), int(r['rss_bytes']) / 1024))
    with (root / 'binaries.csv').open() as stream:
        sizes = [(r['name'], r['bytes']) for r in csv.DictReader(stream)]
    if (len(cli), len(files)) != (20, 4):
        raise ValueError('Incomplete Python workload set')
    report('python', ['zembed', 'cpython', 'rustpython'], sizes, [
        ('CLI', 'RustPython means Nanocode. N counts body iterations or input blocks for '
         '`lines` and `jsonl`. Each process starts once. `join` reads a dictionary.', cli, True),
        ('SDK files', 'The SDK uses a private volume. Controls use host files. '
         'Readback matches, but storage differs.', files, False),
    ], 7)


def libraries():
    root = bench / 'pylib'
    data = json.loads((root / 'libraries-7c616a0.json').read_bytes())
    m = data['machine']
    groups = {'json': {}, 'numpy': {}, 'pandas': {}, 'matplotlib': {}}
    packages = dict(json='json', records='json', dot='numpy', vectors='numpy',
                    group='pandas', rows='pandas', plot='matplotlib', line='matplotlib')
    if m['affinity'] != [2] or data['rounds'] != 4 or len(data['samples']) != 96:
        raise ValueError('Expected four rounds of eight programs at three widths on CPU 2')
    for key, rows in data['samples'].items():
        name, count, subject = key.split('/')
        source = (root / (name + '.py')).read_bytes()
        if hashlib.sha256(source).hexdigest() != m['source_sha256'][name]:
            raise ValueError(name)
        for index, r in enumerate(rows, 1):
            record(groups[packages[name]], (name, int(count)), subject, index,
                   (round(r['cpu_ms'] * 1000), round(r['wall_ms'] * 1e6), r['peak_rss_kib']))
    sizes = [('Native', m['binary_bytes']), ('Wasm without Node', m['wasm_bytes']),
             ('CPython', m['python_exe_bytes']), ('Nanocode', m['nanocode_bytes'])]
    sizes.extend((name + ' with dependencies', entry['standalone_bytes'])
                 for name, entry in m['install']['incremental'].items())
    report('pylib', ['zembed', 'wasm', 'cpython', 'nanocode'], sizes, [
        ('JSON', 'N fresh jobs per process. Records checks the entire serialization.',
         groups['json'], True),
        ('NumPy', 'Integer lists only. Vectors prints the last of 32 dot products.',
         groups['numpy'], True),
        ('pandas', 'String labels and integer columns only.', groups['pandas'], True),
        ('Matplotlib', 'No ranking. The references render labels and store files. '
         'Zembed checks path coordinates in memory.', groups['matplotlib'], False),
    ], data['rounds'])


if __name__ == '__main__':
    shell()
    python()
    libraries()
