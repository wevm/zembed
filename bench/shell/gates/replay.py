"""Replay captured Bash inputs, including pre-call file state, on both private engines and /w."""
from collections import Counter
import json
from pathlib import Path
from statistics import median
import subprocess as sp
import sys
import tempfile

base = Path(__file__).resolve().parents[4]
tools = base / 'shell-gates'
router = base / 'router-build/target/debug/hand-router'
paths = ['.keep', 'a.txt', 'b.txt', 'd/c.txt', 'd/e/f.txt']
sep = '\x1f'
absent = '\x1e'


def execute(call, arm):
    nano = arm == 'nano'
    exe = tools / ('target/release/compare' if nano else 'candidate')
    source = call['source']
    if arm == 'private':
        source = source.replace('/w', '/work')
    fields = ['mounted', source] if arm == 'mounted' else [source]
    for name, data in call['before'].items():
        assert name in paths
        fields.extend([name if nano else '/work/' + name, data])
    assert all(sep not in s and absent not in s for s in fields)
    with tempfile.TemporaryFile(dir=tools) as out:
        proc = sp.run([tools / 'measure', str(out.fileno()), exe, sep.join(fields)],
                      pass_fds=(out.fileno(),), stdin=sp.DEVNULL, cwd=tools, timeout=6,
                      capture_output=True, check=True)
        wall, user, system, rss, code = map(int, proc.stdout.split())
        out.seek(0)
        parts = out.read().decode().split(sep)
    route = 'workspace' if nano else parts.pop(0)
    calls = int(parts.pop(0)) if arm == 'mounted' else None
    if len(parts) != len(paths) + 1:
        raise ValueError((arm, call, parts, proc.stderr))
    files = {p: data for p, data in zip(paths, parts) if data != absent}
    return dict(route=route, calls=calls, files=files, stdout=parts[-1], stderr=proc.stderr.decode(),
                code=code, wall_ns=wall, cpu_us=user + system, rss_kib=rss)


def verdict(call, reference, result):
    if call['route'] == 'hand':
        return ('refused' if result['route'] == 'unsupported' and result['code'] == 2
                and result['stderr'] in ('Unsupported', 'Denied') and not result['stdout']
                and not result['calls'] and result['files'] == call['before'] else 'unsafe')
    for key in ('route', 'code', 'stderr', 'stdout', 'files'):
        if reference[key] != result[key]:
            return key
    return 'match'


def report(rows):
    print('calls', Counter(r['route'] for r in rows))
    for arm in ['private', 'mounted']:
        print(arm, Counter(r['verdict'][arm] for r in rows))
        print('diagnostics', Counter(r[arm]['stderr'] for r in rows if r[arm]['stderr']))
        partial = [r for r in rows if r['verdict'][arm] not in ('match', 'refused')
                   and r[arm]['files'] != r['before']]
        print('changed files on mismatch', sorted({(r['seed'], r['op']) for r in partial}))
        for python in (False, True):
            group = [r for r in rows if r['verdict'][arm] == 'match'
                     and ('python3' in r['source']) == python]
            if not group:
                continue
            for name in ['nano', arm]:
                values = [r[name] for r in group]
                print(arm, 'python' if python else 'shell', len(group), name,
                      'median wall_us cpu_us rss_KiB', round(median(v['wall_ns'] for v in values)/1000, 1),
                      median(v['cpu_us'] for v in values), median(v['rss_kib'] for v in values))


def main(folder, rounds):
    calls = [json.loads(line) for line in (folder / 'stack.jsonl').read_text().splitlines()]
    outputs = (folder / 'stack.outputs.jsonl').read_text().splitlines()
    if len(calls) != 150 or rounds < 1:
        raise ValueError('Expected the complete 16-seed trace and at least one trial')
    expected = []
    for call, line in zip(calls, outputs, strict=True):
        reply = json.loads(line)
        if any(reply[k] != call[k] for k in ('seed', 'op', 'route')):
            raise ValueError((call, reply))
        route = sp.check_output([router, 'classify'], input=call['source'], text=True).strip()
        if route != ('hand' if call['route'] == 'hand' else 'workspace'):
            raise ValueError((call, route))
        if route == 'hand':
            if reply['success'] or reply['output'] != 'this Hand runs no Bash; nothing was dispatched':
                raise ValueError(reply)
            expected.append(None)
        else:
            body = json.loads(reply['output'])
            if not reply['success'] or body['truncated'] or body['interrupted']:
                raise ValueError(reply)
            expected.append((body['exit_code'], body['stdout'], body['stderr']))
        call['decision'] = route
    rows = []
    with (folder / 'replay.jsonl').open('w') as out:
        for trial in range(rounds + 1):
            for index, call in enumerate(calls):
                arms = ['private', 'mounted']
                if call['decision'] == 'workspace':
                    arms.append('nano')
                offset = (index + trial) % len(arms)
                row = dict(call, trial=trial)
                for arm in arms[offset:] + arms[:offset]:
                    row[arm] = execute(call, arm)
                if 'nano' in row:
                    actual = tuple(row['nano'][k] for k in ('code', 'stdout', 'stderr'))
                    if actual != expected[index]:
                        raise ValueError((row, expected[index]))
                row['verdict'] = {a: verdict(call, row.get('nano'), row[a])
                                  for a in ['private', 'mounted']}
                print(json.dumps(row), file=out, flush=True)
                rows.append(row)
    report([r for r in rows if r['trial']])
    with (folder / 'unresolved.jsonl').open('w') as out:
        for row in rows:
            if row['trial'] == 1 and any(v not in ('match', 'refused') for v in row['verdict'].values()):
                print(json.dumps(row), file=out)
    if any(v not in ('match', 'refused') for r in rows for v in r['verdict'].values()):
        raise SystemExit(1)


if __name__ == '__main__':
    main(Path(sys.argv[1]), int(sys.argv[2]))
