"""Compare the line worker and Wasm bridge with CPython and exercise process loss."""
from contextlib import redirect_stdout
from io import BytesIO, StringIO
import json
from pathlib import Path
import random
import re
import select
import signal
import subprocess
import sys
import xml.etree.ElementTree as xml

import matplotlib.pyplot as plt

native, wasm = sys.argv[1:]
root = Path(__file__).resolve().parent
backends = ([native, '--worker'], ['node', root / 'worker.ts', wasm])
plot = "import matplotlib.pyplot as p\np.plot([0,1,2],[2,5,3])\np.savefig('line.svg')"


def start(source, *packages):
    return dict(argv=['python3', '-c', source], packages=packages)


def exchange(child, frame):
    child.stdin.write((json.dumps(frame) + '\n').encode())
    child.stdin.flush()
    if not select.select([child.stdout], [], [], 5)[0]:
        raise TimeoutError(frame)
    return json.loads(child.stdout.readline())


def worker(command):
    return subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def geometry(svg):
    figure = xml.fromstring(svg)
    path, = [p.attrib['d'] for p in figure.iter('{http://www.w3.org/2000/svg}path')
             if '#1f77b4' in str(p.attrib)]
    return figure.attrib['viewBox'], re.findall(r'[ML]', path), list(map(float, re.findall(r'[\d.]+', path)))


def differential(child):
    rng = random.Random(42)
    for case in range(100):
        count = (5, 15, 16, 32, 63)[case % 5]
        a, b = ([rng.randrange(-20, 21) for _ in range(count)] for _ in range(2))
        # Exercise the last bin and a late fallback to heap sort.
        labels = ['β', 'alpha', 'a', '', 'z', 'east', 'west', 'ab', 'c'][:1 + case % 9]
        keys = (rng.choices(labels[:-1] or labels, k=count) + labels)[-count:]
        data = dict(k=keys, v=a, second=b)
        text = json.dumps([data, 'plain"before\\after\nβ\x7f'])
        if case % 3 == 0:
            b = b[:-1] + [0.5]
        for source, packages in [
            (f'import numpy as np\nprint(np.dot({a},{b}))', ['numpy']),
            (f'import pandas as pd\nprint(pd.DataFrame({data!r}).groupby("k").sum().to_dict())', ['pandas']),
            (f'import json\nprint(json.dumps(json.loads({text!r})))', []),
            (f'import statistics\nprint(statistics.median({a}))', []),
        ]:
            with redirect_stdout(StringIO()) as expected:
                exec(source, {})
            result = exchange(child, start(source, *packages))
            assert result == dict(code=0, stderr='', stdout=expected.getvalue()), (source, result)


def authority(child, reference):
    result = exchange(child, start("import os\nprint(os.getenv('HOME'))"))
    assert result == dict(code=1, stdout='', stderr='AttributeError\n'), result
    for module in ['numpy', 'pandas', 'matplotlib.pyplot']:
        result = exchange(child, start('import ' + module + ' as p'))
        assert result == dict(code=1, stdout='', stderr='ModuleNotFoundError\n'), result
    for source, path in [("print(open('secret').read())", 'secret'),
                         ("import os\nprint(os.path.exists('secret'))", 'secret'),
                         ("import socket", 'socket.py'), ("import subprocess", 'subprocess.py')]:
        req = exchange(child, start(source, 'numpy', 'pandas', 'matplotlib'))
        assert req == dict(id=1, path=path, kind='read', data=''), req
        result = exchange(child, dict(id=req['id'], status='denied'))
        assert result == dict(code=1, stdout='', stderr='PermissionError\n'), result
    for status, message in [('denied', 'PermissionError\n'), ('uncertain', 'Uncertain\n'), ('ok', '')]:
        req = exchange(child, start(plot, 'matplotlib'))
        assert req['kind'] == 'write' and req['path'] == 'line.svg'
        assert geometry(req['data']) == reference
        assert exchange(child, dict(id=req['id'] + 1, status='ok')) is None
        reply = dict(id=req['id'], status=status)
        result = exchange(child, reply)
        assert result == dict(code=int(bool(message)), stdout='', stderr=message), result
        assert exchange(child, reply) is None


def crash(command, reference):
    with worker(command) as child:
        req = exchange(child, start(plot, 'matplotlib'))
        assert geometry(req['data']) == reference
        child.kill()
        assert child.wait(timeout=5) == -signal.SIGKILL
    # No durable VM state exists. A new process must refuse a stale receipt, not replay source.
    with worker(command) as fresh:
        assert exchange(fresh, dict(id=req['id'], status='ok')) is None
        denied = exchange(fresh, start(plot))
        assert denied == dict(code=1, stdout='', stderr='ModuleNotFoundError\n')


if not __debug__:
    raise RuntimeError('Run without -O to check results.')
buf = BytesIO()
plt.plot([0, 1, 2], [2, 5, 3])
plt.savefig(buf, format='svg')
plt.close()
reference = geometry(buf.getvalue())
for command in backends:
    with worker(command) as child:
        differential(child)
        authority(child, reference)
    crash(command, reference)
    print(command[0], '400 programs, grants, SVG geometry and stale receipt after SIGKILL passed')
