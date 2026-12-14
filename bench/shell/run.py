"""Run serial Linux CLI samples and retain mismatches alongside successful samples."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import tempfile
import time

here = Path(__file__).resolve().parent
nano = here.parents[2] / 'nano-ref'
if not nano.exists():
    nano = here.parents[2] / 'nano'
pin = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'
# Each tuple specifies source, stdout, status and diagnostic presence.
cases = {
    'printf': (r"printf '%s\n' 'one two'", 'one two\n', 0, False),
    'echo': ('echo one two', 'one two\n', 0, False),
    'pipeline': (r"printf '31\n11\n' | sort -n", '11\n31\n', 0, False),
    'lists': ('false && echo skip || echo yes; true || echo skip; echo end',
              'yes\nend\n', 0, False),
    'files': (r"printf '%s\n' first > note && echo second >> note && cat note",
              'first\nsecond\n', 0, False),
    'failure': ('echo before; false', 'before\n', 1, False),
    'syntax': ('echo bad &&', '', 2, True),
}
# Nano bin/nanocode-sim/src/workspacestack.rs at the pin, with relative paths.
workspace = {
    'overwrite': ("printf '%s' 'abc' > a.txt\nprintf '%s' 'b' > a.txt\ncat a.txt",
                  'b', 0, False),
    'append': ("printf '%s' 'ab' > a.txt\nprintf '%s' 'c' >> a.txt\ncat a.txt",
               'abc', 0, False),
    'remove': ("printf '%s' 'ab' > b.txt\nrm -f b.txt\nrm -f b.txt\n"
               "printf '%s' 'c' >> b.txt\ncat b.txt", 'c', 0, False),
    'list': ("printf '%s' 'a' > .keep\nprintf '%s' 'b' > a.txt\nls .; cat .keep",
             'a.txt\na', 0, False),
    'syntax': ("printf '%s' 'prefix'; rm -f a.txt &&", '', 2, True),
    'unsupported': ("printf '%s' 'prefix'; printf '%s' 'a' > a.txt; cargo build", '', 2, True),
}


def metadata(shells, selected):
    def read(path):
        return Path(path).read_text().strip()

    def info(path):
        return dict(path=str(path), bytes=path.stat().st_size,
                    sha256=hashlib.sha256(path.read_bytes()).hexdigest())

    scope = Path('/sys/fs/cgroup' + read('/proc/self/cgroup').split('::')[-1])
    limits = {str(p): read(p) for d in (scope, *scope.parents) if 'cgroup' in d.parts
              for p in (d / 'cpu.max', d / 'memory.max') if p.exists()}
    meta = dict(time=time.time(), kernel=platform.release(), machine=platform.machine(),
                cpu=next(x for x in read('/proc/cpuinfo').splitlines() if 'model name' in x),
                memory=read('/proc/meminfo').splitlines()[0], limits=limits,
                affinity=sorted(os.sched_getaffinity(0)), load=os.getloadavg(),
                binaries={k: info(v) for k, v in shells.items()}, cases=selected)
    if 'psh' in shells:
        meta['nano'] = subprocess.check_output(['git', '-C', nano, 'rev-parse', 'HEAD'],
                                               text=True).strip()
        if meta['nano'] != pin:
            raise SystemExit(f'Expected nano-ref at {pin}')
        meta['packages'] = subprocess.check_output(['dpkg-query', '-W', 'dash', 'bash'], text=True)
    return meta


def sample(path, case, count, tools, selected):
    results = tools.parent
    if case == 'fleet':
        source, stdout, _, _ = cases['pipeline']
        with tempfile.TemporaryDirectory(dir=results) as folder:
            child = subprocess.run([tools / 'fleet', str(count), path, source, stdout],
                                   stdin=subprocess.DEVNULL, cwd=folder, capture_output=True,
                                   check=True, timeout=8)
        wall, user, system, rss, errors = map(int, child.stdout.split())
        return dict(wall_ns=wall, user_us=user, system_us=system, rss_kib=rss,
                    errors=([errors] if errors or child.stderr else []),
                    stderr=child.stderr.decode(errors='replace'))
    source, stdout, status, diagnostic = selected[case]
    script = '\n'.join([source] * count)
    with (tempfile.TemporaryDirectory(dir=results) as folder,
          tempfile.TemporaryFile(dir=results) as out):
        child = subprocess.run([tools / 'measure', str(out.fileno()), path, script],
                               stdin=subprocess.DEVNULL, cwd=folder, pass_fds=(out.fileno(),),
                               capture_output=True, check=True, timeout=5)
        wall, user, system, rss, code = map(int, child.stdout.split())
        out.seek(0)
        actual = out.read()
        errors = []
        if code != status:
            errors.append('exit')
        if actual != (stdout * count).encode():
            errors.append('stdout')
        if bool(child.stderr) != diagnostic:
            errors.append('stderr')
        elif case == 'unsupported' and child.stderr != b'Unsupported':
            errors.append('stderr')
        row = dict(wall_ns=wall, user_us=user, system_us=system, rss_kib=rss, exit=code,
                   errors=errors, stderr=child.stderr.decode(errors='replace'))
        if errors:
            row.update(stdout=actual.decode(errors='replace'))
        return row


def summary(rows):
    print('case n shell mismatches wall_p50_us wall_p95_us cpu_p50_us rss_p50_KiB rss_max_KiB')
    for key, group in sorted(rows.items()):
        ok = [r for r in group if not r['errors']]
        print(*key, len(group) - len(ok), end=' ')
        if not ok:
            print('no matching samples')
            continue
        wall = sorted(r['wall_ns'] / 1000 for r in ok)
        cpu = [r['user_us'] + r['system_us'] for r in ok]
        rss = [r['rss_kib'] for r in ok]
        print(round(statistics.median(wall), 1), round(wall[math.ceil(len(ok)*.95)-1], 1),
              statistics.median(cpu), statistics.median(rss), max(rss))
    print('case shell paired_rounds extra_wall_p50_us extra_cpu_p50_us')
    for case, n, name in sorted(rows):
        if n != 50 or case == 'fleet':
            continue
        pairs = [(a, b) for a, b in zip(rows[case, 1, name], rows[case, n, name])
                 if not a['errors'] and not b['errors']]
        if pairs:
            wall = [(b['wall_ns'] - a['wall_ns']) / 49000 for a, b in pairs]
            cpu = [(b['user_us'] + b['system_us'] - a['user_us'] - a['system_us']) / 49
                   for a, b in pairs]
            print(case, name, len(pairs), round(statistics.median(wall), 2),
                  round(statistics.median(cpu), 2))


def metrics(rows, meta):
    def subject(name):
        return f'{name}: ' if len(meta['binaries']) > 1 else ''

    for name, binary in meta['binaries'].items():
        yield f"{subject(name)}shell-size {binary['bytes']}B"
    for (case, n, name), group in sorted(rows.items()):
        if any(r['errors'] for r in group):
            continue
        prefix = f'{subject(name)}shell-{case}-{n}'
        wall = statistics.median(r['wall_ns'] for r in group)
        cpu = statistics.median(r['user_us'] + r['system_us'] for r in group)
        rss = statistics.median(r['rss_kib'] for r in group)
        yield f'{prefix}-wall {wall / 1e6:.6f}ms'
        p95 = sorted(r['wall_ns'] for r in group)[math.ceil(len(group) * .95) - 1]
        yield f'{prefix}-p95 {p95 / 1e6:.6f}ms'
        yield f'{prefix}-cpu {cpu / 1000:.4f}ms'
        yield f'{prefix}-rss {int(rss * 1024)}B'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate', type=Path,
                        default=here.parents[1] / 'zig-out/bin/shell-probe')
    parser.add_argument('--candidate-only', action='store_true', help='Skip reference shells.')
    parser.add_argument('--workspace', action='store_true', help='Run private workspace cases.')
    parser.add_argument('--results', type=Path,
                        help='Directory for raw samples and the optional psh executable.')
    parser.add_argument('--metrics', action='store_true', help='Print Uphill metric lines.')
    parser.add_argument('--rounds', type=int, default=31)
    parser.add_argument('--name', default=f'run-{time.time_ns()}')
    args = parser.parse_args()
    if not args.name.replace('-', '').isalnum() or args.rounds < 1:
        parser.error('Use a simple run name and positive round count.')
    base = here.parents[1] / 'zig-out' if args.candidate_only else here.parents[2]
    results = (args.results or base / 'shell-results').resolve()
    shells = {}
    if not args.candidate_only:
        shells.update(dash=Path('/bin/dash'), bash=Path('/bin/bash'), psh=results / 'psh')
    shells['zembed'] = args.candidate.resolve(strict=True)
    selected = workspace if args.workspace else cases
    meta = metadata(shells, selected)
    core = max(meta['affinity'])
    meta.update(core=core, rounds=args.rounds)
    os.sched_setaffinity(0, {core})
    rows = {}
    names = list(shells)
    results.mkdir(parents=True, exist_ok=True)
    failed = False
    evidence = results / (args.name + '.jsonl')
    with tempfile.TemporaryDirectory(dir=results) as folder, evidence.open('x') as raw:
        tools = Path(folder)
        for tool in ('measure', 'fleet'):
            subprocess.run(['cc', '-Wall', '-Wextra', '-static', '-O2', here / (tool + '.c'),
                            '-o', tools / tool], check=True)
        print(json.dumps(meta), file=raw)
        for i in range(args.rounds + 1):
            for index, case in enumerate(workspace if args.workspace else [*cases, 'fleet']):
                for n in ([1] if case in ('syntax', 'unsupported') else [1, 10, 50]):
                    start = (i + index + n) % len(names)
                    for name in names[start:] + names[:start]:
                        # Only the private shell must reject the Hand-only suffix.
                        if case == 'unsupported' and name != 'zembed':
                            continue
                        row = sample(shells[name], case, n, tools, selected)
                        row.update(case=case, n=n, shell=name, round=i)
                        print(json.dumps(row), file=raw)
                        if row['errors'] and not failed:
                            print(f'Mismatch: {row}. Samples: {evidence}', file=sys.stderr)
                            failed = True
                        if i:
                            rows.setdefault((case, n, name), []).append(row)
    if failed:
        if args.workspace and not args.metrics:
            summary(rows)
        raise SystemExit(1)
    if target := os.getenv('UPHILL_METRICS'):
        with Path(target).open('a') as stream:
            print(*metrics(rows, meta), sep='\n', file=stream)
    if args.metrics:
        print(*metrics(rows, meta), sep='\n')
    else:
        summary(rows)


if __name__ == '__main__':
    main()
