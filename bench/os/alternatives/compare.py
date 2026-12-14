"""Measure isolated Linux JS hosts without changing the OS driver or its scores."""
import csv
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time


def launch(command, env):
    # The pylib launcher duplicates stdin onto the child's stdout. Time the first visible bytes.
    read, write = os.pipe()
    with os.fdopen(read, 'rb') as output, os.fdopen(write, 'wb') as sink:
        start = time.monotonic_ns()
        with subprocess.Popen(['zig-out/measure', *command], env=env, stdin=sink,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            sink.close()
            if not select.select([output], [], [], 60)[0]:
                raise TimeoutError(command)
            first = time.monotonic_ns() - start
            stats, errors = child.communicate(timeout=60)
            if child.returncode or errors:
                raise RuntimeError(command, errors)
            wall, user, system, peak = map(int, stats.split())
            text = output.read().decode()
            return [wall, (user + system) * 1000, peak * 1024, first if text else ''], text


def passes(text, owners, name):
    lines = text.splitlines()
    if len(lines) != 2:
        raise ValueError(text)
    for line in lines:
        wall, cpu, resume, peak, snapshot, answer = line.split(',')
        values = list(map(int, (wall, cpu, resume, peak, snapshot)))
        if min(values) <= 0 or values[2] > values[0] or answer != '42/42B':
            raise ValueError(line)
        if values[4] != owners * (988 if name == 'nano' else 4018):
            raise ValueError(snapshot)
        yield from values
        yield answer


def main():
    nano = Path(sys.argv[1]).resolve(strict=True)
    node, bun, deno = (shutil.which(name) for name in ('node', 'bun', 'deno'))
    worker = 'bench/os/wasm.mjs'
    slots = dict(MIMALLOC_PURGE_DELAY='0', BUN_JSC_maxNumWasmFastMemories='512')
    hosts = {
        'node': ([node, '--experimental-wasm-custom-descriptors', worker], {}),
        'nano': ([nano], {}),
        'bun': ([bun, worker], {}),
        'bun-slots': ([bun, '--smol', worker], slots),
        'bun-small': ([bun, '--smol', worker], dict(slots, BUN_JSC_useJIT='false')),
        'deno': ([deno, 'run', '-A', worker], {}),
        'deno-compiled': (['zig-out/alt-v8'], {}),
    }
    for name, (command, env) in hosts.items():
        if name != 'nano' and launch([*command, 'check'], env)[1] != 'ok\n':
            raise ValueError(name)
    rows = []
    for owners, rounds in [(0, 11), (1, 15), (10, 3), (50, 3)]:
        order = list(hosts) if owners else ['node', 'bun', 'bun-slots', 'bun-small', 'deno']
        if owners > 1:
            # Stock JSC exhausts its fast-memory slots on larger fleets.
            order.remove('bun')
        for trial in range(rounds):
            for name in order:
                command, env = hosts[name]
                if owners:
                    stats, text = launch([*command, str(owners)], env)
                    rows.append([name, owners, trial, *stats, *passes(text, owners, name)])
                else:
                    cmd = [*command[:-1], '-e', '0'] if name != 'deno' else [deno, 'eval', '0']
                    stats, text = launch(cmd, env)
                    if text:
                        raise ValueError(text)
                    rows.append([name, owners, trial, *stats, *([''] * 12)])
            order = order[1:] + order[:1]
    writer = csv.writer(sys.stdout, lineterminator='\n')
    fields = ['wall_ns', 'cpu_ns', 'resume_ns', 'peak_bytes', 'snapshot_bytes', 'answer']
    writer.writerow(['host', 'owners', 'round', 'process_ns', 'process_cpu_ns', 'process_peak_bytes',
                     'first_output_ns',
                     *(phase + '_' + field for phase in ('cold', 'warm') for field in fields)])
    writer.writerows(rows)


if __name__ == '__main__':
    main()
