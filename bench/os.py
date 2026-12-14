"""Run the five Linux drivers serially. Only publish a complete set of candidate items."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

out = Path('zig-out/os')
widths = (1, 10, 50)


def collect(folder):
    def run(name, command, suffix):
        metrics = folder / f'{name}.metrics'
        with (folder / f'{name}.{suffix}').open('w') as stream:
            subprocess.run(command, check=True, stdout=stream, timeout=180,
                           env=dict(os.environ, UPHILL_METRICS=str(metrics.resolve())))

    run('files', ['node', 'bench/files-tools.ts', '1'], 'jsonl')
    with (folder / 'forks.metrics').open('w') as stream:
        subprocess.run([out / 'run-forks', out / 'forks/bin', folder / 'forks.csv'],
                       check=True, stdout=stream, timeout=180)
    run('jobs', [out / 'jobs'], 'csv')
    run('shell', [sys.executable, '-I', 'bench/shell/run.py', '--candidate-only',
                  '--results', folder, '--rounds', '1'], 'txt')
    run('python', [sys.executable, '-I', 'bench/pylib/bench.py', out / 'candidate',
                   out / 'candidate.min.wasm', '--candidate-only', '--rounds', '1'], 'json')


def items():
    # Select each candidate by its original subject. Controls never stand in for missing data.
    for n in widths:
        for case in ('seed', 'read', 'handle', 'glob', 'grep', 'edit', 'patch', 'temporary'):
            name = f'files-{case}-{n}'
            for field in ('wall', 'cpu'):
                yield field, name, f'zembed: {name}-{field}'
        yield 'rss', f'files-{n}', f'zembed: files-{n}-rss'
        yield 'rss', f'forks-{n}', f'zembed: forks-rss-{n}-p50'
        for phase in ('cold', 'warm'):
            yield 'wall', f'forks-{phase}-{n}', f'zembed: forks-{phase}-{n}-p50'
            yield 'cpu', f'forks-{phase}-{n}', f'zembed: forks-{phase}-cpu-{n}-p50'
            for field in ('wall', 'cpu', 'rss'):
                yield field, f'jobs-{phase}-{n}', f'job: jobs-{field}-p50 {phase}-{n}'
        for field in ('wall', 'cpu', 'rss'):
            for case in ('printf', 'echo', 'pipeline', 'lists', 'files', 'failure', 'syntax', 'fleet'):
                if case == 'syntax' and n != 1:
                    continue
                yield field, f'shell-{case}-{n}', f'shell-{case}-{n}-{field}'
            for case in ('dot', 'group', 'plot', 'json'):
                for host in ('zembed', 'wasm'):
                    yield (field, f'pylib-{host}-{case}-{n}',
                           f'{host}: pylib-{case}-batch-{n}-{field}-p50')
    yield 'size', 'forks', 'zembed: forks-size'
    yield 'size', 'shell', 'shell-size'
    yield 'size', 'pylib-native', 'zembed: pylib-executable'
    yield 'size', 'pylib-wasm', 'wasm: pylib-module'


def normalize(folder):
    values = {}
    for path in folder.glob('*.metrics'):
        for line in path.read_text().splitlines():
            key, value = line.rsplit(' ', 1)
            if key in values:
                raise ValueError(f'Duplicate measurement: {key}')
            values[key] = value
    for field, item, key in items():
        value = values[key]
        unit = 'B' if field in ('rss', 'size') else '(?:ns|ms)'
        match = re.fullmatch(r'(\d+(?:\.\d+)?)' + unit, value)
        if not match or float(match[1]) <= 0:
            raise ValueError(f'Invalid {key}: {value}')
        yield f'os-{field} {item} {value}\n'
    yield f'os-size files-wasm {Path("zig-out/bin/zembed-fs.wasm").stat().st_size}B\n'


if __name__ == '__main__':
    if not os.getenv('OS_METRICS_BUILT'):
        subprocess.run(['sh', 'bench/os-build.sh'], check=True)
    os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
    folder = Path(tempfile.mkdtemp(dir=out, prefix='samples-'))
    print(f'OS samples: {folder}', file=sys.stderr)
    collect(folder)
    lines = ''.join(normalize(folder))
    if target := os.getenv('UPHILL_METRICS'):
        with Path(target).open('a') as stream:
            stream.write(lines)
    else:
        sys.stdout.write(lines)
