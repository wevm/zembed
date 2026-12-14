"""Compare Nanocode reads and SDK write/read cycles in paired Linux processes."""

import argparse
import os
from pathlib import Path
import select
from statistics import median
import subprocess
import tempfile
import time


def sample(binary, mode):
    with tempfile.TemporaryDirectory(dir=binary.parent, prefix='mount-cost-') as scratch:
        env = dict(os.environ, MOUNT_COST=mode, MOUNT_RUN=scratch)
        start = time.monotonic_ns()
        with subprocess.Popen([binary], env=env, stdout=subprocess.PIPE, text=True) as child:
            if not select.select([child.stdout], [], [], 60)[0]:
                child.kill()
                raise TimeoutError(mode)
            output = child.stdout.read()
            _, status, usage = os.wait4(child.pid, 0)
            wall = (time.monotonic_ns() - start) / 1e9
            child.returncode = os.waitstatus_to_exitcode(status)
            if child.returncode:
                raise subprocess.CalledProcessError(child.returncode, [binary, mode])
    marker, name, count, size = output.split()
    if (marker, name) != ('MOUNT_COST', mode) or min(int(count), int(size)) <= 0:
        raise ValueError(output)
    return (int(count), int(size)), (wall, usage.ru_utime + usage.ru_stime, usage.ru_maxrss)


def compare(binary, repetitions, pair, unit, before=None):
    baseline, candidate = pair
    samples = {mode: [] for mode in pair}
    workload = None
    for index in range(repetitions):
        for mode in pair if index % 2 == 0 else reversed(pair):
            if before and mode == baseline:
                current, values = sample(before, candidate)
            else:
                current, values = sample(binary, mode)
            if workload is not None and current != workload:
                raise ValueError(f'workload mismatch: {current} != {workload}')
            workload = current
            samples[mode].append(values)
            wall, cpu, rss = values
            print(f'{index + 1} {mode} {wall:.6f} {cpu:.6f} {rss}', flush=True)

    count, size = workload
    print(f'Medians per {unit} ({count} per run, {size} bytes each).')
    print('mode wall_us/unit cpu_us/unit peak_KiB/process')
    deltas = [tuple(y - x for x, y in zip(a, b))
              for a, b in zip(samples[baseline], samples[candidate])]
    samples[f'{candidate}-{baseline}'] = deltas
    for label, runs in samples.items():
        wall, cpu, rss = map(median, zip(*runs))
        print(f'{label} {wall * 1e6 / count:.3f} {cpu * 1e6 / count:.3f} {rss:g}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--before', type=Path, help='pair identical guarded jobs across revisions')
    parser.add_argument('--repetitions', type=int, default=6)
    args = parser.parse_args()
    if args.repetitions < 2:
        parser.error('at least two repetitions required to alternate order')
    mounted = args.binary.resolve(strict=True)
    print('Whole process including startup, one SDK seed write and one warm read.')
    print('CPU sums user and system time. Differences use paired runs.')
    print('pair mode wall_s cpu_s peak_KiB')
    before = args.before.resolve(strict=True) if args.before else None
    compare(mounted, args.repetitions, ('before' if before else 'unguarded', 'guarded'),
            'steady runtime read', before)
    compare(mounted, args.repetitions, ('before' if before else 'reopen', 'handoff'),
            'SDK replace + runtime read', before)
