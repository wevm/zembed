import json, pathlib, sys
here = pathlib.Path(__file__).resolve().parents[4] / 'shell-gates'
sys.dont_write_bytecode = True
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import run

cases = {
    'control': ("printf '%s' 'abc' > a.txt\ncat a.txt", 'abc', 0, False),
    'scalar': ("python3 -c 'print(31+11)'", '42\n', 0, False),
    'alias': ("python -c 'import sys; print(sys.argv[1])' 'a b'", 'a b\n', 0, False),
    'put': ('''python3 -c "open('a.txt', 'w').write('abc')"\ncat a.txt''', 'abc', 0, False),
    'append': ('''printf '%s' ab > a.txt\npython3 -c "open('a.txt', 'a').write('c')"\ncat a.txt''', 'abc', 0, False),
    'read': ('''printf '%s' abc > a.txt\npython3 -c "print(open('a.txt').read())"''', 'abc\n', 0, False),
    'skip': ("false && python3 -c 'print(1)' || echo skip", 'skip\n', 0, False),
}
arms = {'nano': here / 'target/release/compare', 'zig': here / 'candidate'}
rounds = int(sys.argv[1])
sizes = list(map(int, sys.argv[3:])) or [1, 10]
rows = {}
failed = 0
with open(sys.argv[2], 'x') as out:
    print(json.dumps(run.metadata(arms, cases)), file=out)
    for i in range(rounds+1):
        for j, case in enumerate(cases):
            for n in sizes:
                for arm in (list(arms) if (i+j+n)%2 else list(reversed(arms))):
                    row = run.sample(arms[arm], case, n, here, cases)
                    row.update(case=case, n=n, shell=arm, round=i)
                    print(json.dumps(row), file=out, flush=True)
                    if row['errors']:
                        if failed < 10: print(row)
                        failed += 1
                    if i: rows.setdefault((case, n, arm), []).append(row)
run.summary(rows)
print('mismatches including warmups:', failed)
sys.exit(bool(failed))
