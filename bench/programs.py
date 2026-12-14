"""Compare matching programs from their original driver samples, without pooling hosts."""
import csv
import gzip
import json
import math
from collections import defaultdict
from pathlib import Path
from statistics import median

root = Path(__file__).parent
widths = (1, 10, 50)


def files():
    digests = set()
    with (root / 'files-tools-samples.jsonl').open() as stream:
        for row in map(json.loads, stream):
            if row['backend'] == 'memory':
                continue
            digests.add(row['sha256'])
            n = row['sessions']
            count = row['operations']
            key = row['workload'], n, row['backend'], row['round']
            yield key, (row['cpu_us'] / count / 1000, row['wall_ns'] / count / 1e6)
            if row['workload'] == 'temporary':
                yield ('process', *key[1:]), (None, None, row['peak_bytes'] / 2**20)
    if len(digests) != 1:
        raise ValueError('File corpora differ')


def shells():
    with gzip.open(root / 'shell/matched.jsonl.gz', 'rt') as stream:
        metadata = json.loads(next(stream))
        for row in map(json.loads, stream):
            if row['errors']:
                raise ValueError(row)
            if row['round'] == 0:
                continue
            key = row['case'], row['n'], row['shell'], row['round']
            yield key, ((row['user_us'] + row['system_us']) / 1000,
                        row['wall_ns'] / 1e6, row['rss_kib'] / 1024)
    for shell, data in metadata['binaries'].items():
        yield ('binary', 1, shell, 1), (None, None, None, data['bytes'])


def python():
    with (root / 'python/latest.csv').open() as stream:
        for row in csv.DictReader(stream):
            if row['ok'] != 'true':
                raise ValueError(row)
            key = row['case'], int(row['count']), row['engine'], int(row['round'])
            yield key, (int(row['cpu_us']) / 1000, int(row['wall_ns']) / 1e6,
                        int(row['rss_bytes']) / 2**20)


def libraries():
    samples = json.loads((root / 'pylib/matched.json').read_text())['samples']
    for name, rows in samples.items():
        case, n, engine = name.split('/')
        for index, row in enumerate(rows, 1):
            yield (case, int(n), engine, index), (row['cpu_ms'], row['wall_ms'],
                                                  row['peak_rss_kib'] / 1024)


def compare(samples, cases, engines, rounds):
    groups = defaultdict(dict)
    for (case, n, engine, index), values in samples:
        group = groups[case, n, engine]
        if index in group or any(v is not None and (v <= 0 or not math.isfinite(v)) for v in values):
            raise ValueError((case, n, engine, index, values))
        group[index] = values
    for case, sizes in cases.items():
        for n in sizes:
            rows = []
            for engine in engines:
                group = groups.pop((case, n, engine), {})
                count = 1 if case == 'binary' else rounds
                if set(group) != set(range(1, count + 1)):
                    raise ValueError(f'Incomplete rounds: {case}/{n}/{engine}')
                rows.append(list(zip(*group.values(), strict=True)))
            fields = ('CPU ms', 'Wall ms', 'Peak MiB', 'Bytes')
            for field, columns in zip(fields, zip(*rows, strict=True)):
                if columns[0][0] is not None:
                    yield case, n, field, [median(column) for column in columns]
    if groups:
        raise ValueError(f'Unexpected groups: {list(groups)}')


def section(title, source, notes, engines, rows):
    rows = list(rows)
    print(f'\n## {title}\n\n{notes}\n\n[Samples]({source})\n')
    print('| Lowest median | ' + ' | '.join(engines) + ' | Ties |')
    print('| --- |' + ' ---: |' * (len(engines) + 1))
    for field in ('CPU ms', 'Wall ms', 'Peak MiB'):
        counts = [0] * (len(engines) + 1)
        for case, _, metric, values in rows:
            if field == metric and case != 'plot':
                best = min(values)
                counts[values.index(best) if values.count(best) == 1 else -1] += 1
        print(f'| {field} | ' + ' | '.join(map(str, counts)) + ' |')
    print()
    print('| Workload | Count | Metric | ' + ' | '.join(engines) + ' |')
    print('| --- | ---: | --- |' + ' ---: |' * len(engines))
    for case, n, field, values in rows:
        best = min(values)
        cells = []
        for value in values:
            text = str(value) if field == 'Bytes' else f'{value:.6g}'
            winner = case != 'plot' and value == best and values.count(best) == 1
            cells.append(f'**{text}**' if winner else text)
        print(f'| {case} | {n} | {field} | ' + ' | '.join(cells) + ' |')


if __name__ == '__main__':
    print('# Program comparisons\n\nThese historical runs use different builds. Compare within a row.')
    print('Bold marks a unique lowest median before rounding. A tie has no winner.')
    print('Regenerate with `python3 bench/programs.py > bench/programs.md`.')
    file_cases = 'seed read handle glob grep edit patch temporary process'.split()
    section('Private files', 'files-tools-samples.jsonl',
            'Twelve rounds per owner count. Times cover one operation. Peak covers the whole worker.',
            ['Zembed Wasm', 'Node'],
            compare(files(), dict.fromkeys(file_cases, widths), ['zembed', 'node'], 12))
    shell_cases = dict.fromkeys('printf echo pipeline lists files failure fleet'.split(), widths)
    section('Shell', 'shell/matched.jsonl.gz',
            '31 rounds after warmup. Count means repetitions or concurrent children for fleet. '
            'Fleet RSS covers the largest child. Binary sizes exclude external utilities.',
            ['Zembed', 'psh', 'dash', 'bash'],
            compare(shells(), dict(shell_cases, syntax=[1], binary=[1]),
                    ['zembed', 'psh', 'dash', 'bash'], 31))
    repeats = dict(start=4097, loop=17, sum=17, stdin=33, pin=257, join=1025)
    section('Python CLI', 'python/latest.csv',
            'Seven rounds. Each process runs the indicated iteration count, including startup once.',
            ['Zembed', 'CPython', 'RustPython'],
            compare(python(), {case: [1, n] for case, n in repeats.items()},
                    ['zembed', 'cpython', 'rustpython'], 7))
    section('Python libraries', 'pylib/matched.json',
            'Five cold rounds per batch size. Plot implementations differ in rendering and storage. '
            'The rankings exclude plots.',
            ['Zembed', 'Zembed on Node', 'CPython', 'Nanocode'],
            compare(libraries(), dict.fromkeys(['dot', 'group', 'json', 'plot'], widths),
                    ['zembed', 'wasm', 'cpython', 'nanocode'], 5))
