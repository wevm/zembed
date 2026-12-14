"""Build isolated Zig SDK consumers and compare their checked Linux batches serially."""
import argparse
import csv
import hashlib
import math
import os
from pathlib import Path
import shutil
import statistics
import subprocess

here = Path(__file__).resolve().parent
repo = here.parents[1]
work = repo.parent / 'follow-match'
pins = {
    'baseline': 'e470039440fc18501aba3b915a482b7121941c51',
    'prior': '27813d5ad3907cff86ecbf800b3e1360f9cfdc4b',
}
variants = ('live', 'stored', 'recycle', 'prior', 'candidate')
counts = (1, 10, 50)
rounds = 40
metrics = ('wall_ns', 'cpu_ns', 'peak_rss_bytes')
fields = (*metrics, 'calls', 'records', 'writes', 'hash', 'hits')
sources = (*here.glob('*.zig'), here / 'build.zig.zon', here / 'launch.c')


def controls():
    work.mkdir()
    for source in sources:
        shutil.copy2(source, work)
    for name, pin in pins.items():
        (work / name).mkdir()
        archive = subprocess.check_output(['git', 'archive', pin], cwd=repo)
        subprocess.run(['tar', '-xf', '-'], input=archive, cwd=work / name, check=True)
    # Zig resolves all local dependencies even when only the controls build.
    (work / 'candidate').symlink_to('prior')
    subprocess.run(['cc', '-Os', '-o', 'launch', 'launch.c'], check=True, cwd=work,
                   env={**os.environ, 'TMPDIR': str(work)})
    subprocess.run(['zig', 'build', *variants[:-1], '-j2'], cwd=work, check=True)
    audit(variants[:-1])


def candidate():
    target = work / 'candidate'
    if target.is_symlink():
        target.unlink()
    target.mkdir()
    # Copy the SDK package inputs, including new sources outside the Git index.
    for name in ('build.zig', 'build.zig.zon', 'tools/dictionary.zig', 'tools/jsimage.zig',
                 'tools/pack.zig'):
        (target / name).parent.mkdir(exist_ok=True)
        shutil.copy2(repo / name, target / name)
    shutil.copytree(repo / 'src', target / 'src')
    subprocess.run(['zig', 'build', 'candidate', '-j2'], cwd=work, check=True)


def batch(name, jobs, mode):
    binary = work / 'zig-out/bin' / name
    process = subprocess.run([work / 'launch', binary, str(jobs), mode], capture_output=True,
                             cwd=work, timeout=60)
    if process.returncode or (mode != 'audit' and process.stderr):
        raise RuntimeError((name, jobs, mode, process.returncode, process.stderr[-200:]))
    row = dict(zip(fields, process.stdout.decode().strip().split(','), strict=True))
    stored = name != 'live'
    if (int(row['calls']) != jobs * (5 if stored else 1) or int(row['records']) != jobs * 2
            or int(row['writes']) != jobs * (5 if stored else 0)
            or (int(row['hits']) > 0) != (name == 'recycle')):
        raise ValueError((name, jobs, mode, row))
    return row, process.stderr


def audit(names):
    hashes = {}
    for jobs in counts:
        batch('live', jobs, 'cold')
        row, reference = batch('stored', jobs, 'audit')
        if not reference:
            raise ValueError('Empty audit')
        hashes[jobs] = row['hash']
        for name in names[2:]:
            row, actual = batch(name, jobs, 'audit')
            if actual != reference or row['hash'] != hashes[jobs]:
                raise ValueError(('Checkpoint mismatch', jobs, name))
        print('Audit:', jobs, len(reference), hashlib.sha256(reference).hexdigest(), flush=True)
    return hashes


def measure():
    hashes = audit(variants)
    sizes = {name: (work / 'zig-out/bin' / name).stat().st_size for name in variants}
    groups = {}
    with (work / 'raw.csv').open('x', newline='') as raw:
        writer = csv.writer(raw)
        writer.writerow(['round', 'mode', 'variant', 'jobs', 'binary_bytes', *fields])
        for index in range(rounds):
            offset = index % len(variants)
            for jobs in counts:
                for mode in ('cold', 'warm'):
                    for name in variants[offset:] + variants[:offset]:
                        row, _ = batch(name, jobs, mode)
                        if name != 'live' and row['hash'] != hashes[jobs]:
                            raise ValueError(('Timed checkpoint mismatch', index, name, jobs))
                        writer.writerow([index, mode, name, jobs, sizes[name], *row.values()])
                        groups.setdefault((mode, name, jobs), []).append(row)
            raw.flush()
    with (work / 'summary.csv').open('x', newline='') as summary:
        writer = csv.writer(summary)
        columns = [f'{stat}_{key}' for key in metrics for stat in ('median', 'p95')]
        writer.writerow(['mode', 'variant', 'jobs', 'binary_bytes', *columns])
        for (mode, name, jobs), rows in groups.items():
            values = []
            for key in metrics:
                data = sorted(int(row[key]) for row in rows)
                values.extend([statistics.median(data), data[math.ceil(0.95 * rounds) - 1]])
            writer.writerow([mode, name, jobs, sizes[name], *values])


if __name__ == '__main__':
    actions = {'controls': controls, 'candidate': candidate, 'measure': measure}
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=actions)
    action = parser.parse_args().action
    if action != 'controls':
        for source in sources:
            if source.read_bytes() != (work / source.name).read_bytes():
                raise ValueError('The harness changed. Build fresh controls.')
    actions[action]()
