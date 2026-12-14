"""Compare the two simulator builds and export one row per Bash dispatch."""

from collections import Counter
import json
from pathlib import Path
import subprocess as sp
import sys

root = Path(__file__).resolve().parents[3]
bin_dir = root / '.zig-cache/workspace-stack/target/debug'
destination = Path(sys.argv[1])
reference = sp.check_output([bin_dir / 'workspace-stack'], text=True).splitlines()
trace = sp.check_output([bin_dir / 'capture'], text=True).splitlines()
if reference != [line for line in trace if not line.startswith('{')]:
    raise SystemExit('The trace changed seed digests or statistics')

events = iter(json.loads(line) for line in trace if line.startswith('{'))
rows = {}
passes = Counter()
for call in events:
    key = call['seed'], call['op'], call['route']
    result = next(events)
    if result['success'] != (call['route'] != 'hand'):
        raise SystemExit(f'Unexpected tool outcome at {key}: {result}')
    if rows.setdefault(key, (call, result)) != (call, result):
        raise SystemExit(f'Nonmatching calls or outputs at {key}')
    passes[key] += 1
if set(passes.values()) != {2}:
    raise SystemExit('Expected two identical passes per call')

destination.mkdir(parents=True, exist_ok=True)
with (destination / 'stack.jsonl').open('w') as inputs, \
        (destination / 'stack.outputs.jsonl').open('w') as outputs:
    for (seed, op, route), (call, result) in rows.items():
        print(json.dumps(call), file=inputs)
        print(json.dumps(dict(seed=seed, op=op, route=route, **result)), file=outputs)
print(*reference, sep='\n')
print('Calls:', dict(Counter(route for _, _, route in rows)))
