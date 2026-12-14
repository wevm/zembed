"""Run with python -I so the guest json.py cannot shadow the standard library."""
import sys

if not sys.flags.isolated:
    sys.exit('Run python -I reference.py WORKLOAD COUNT [warm]')

from contextlib import chdir, redirect_stdout
from io import StringIO
from pathlib import Path
from time import perf_counter_ns, process_time_ns

expected = {'dot': '42\n', 'group': "{'v': {'a': 7, 'b': 10}}\n",
            'json': '{"a": [2, 5]}\n', 'plot': '', 'vectors': '11453245440\n',
            'rows': "{'v': {'east': 523776, 'west': 1572352}, 'n': {'east': 512, 'west': 1536}}\n",
            'records': 'True\n', 'line': ''}


def run(source, name):
    namespace = {'__name__': '__main__'}
    with redirect_stdout(StringIO()) as output:
        exec(source, namespace)
    if output.getvalue() != expected[name]:
        raise ValueError((name, output.getvalue()))
    if name in ('plot', 'line'):
        plt = namespace['plt']
        try:
            line, = plt.gca().lines
            n = 128 if name == 'line' else 1
            if list(line.get_xdata()) != [0, 1, 2] * n or list(line.get_ydata()) != [2, 5, 3] * n:
                raise ValueError('Unexpected line coordinates.')
            path = Path('line.svg')
            svg = path.read_bytes()
            path.unlink()
            if b'<svg' not in svg or b'<path' not in svg or not svg.rstrip().endswith(b'</svg>'):
                raise ValueError('Invalid SVG.')
        finally:
            plt.close('all')


def batch(source, name, count, warm):
    if warm:
        for _ in range(50):
            run(source, name)
        start = perf_counter_ns()
        cpu = process_time_ns()
    for _ in range(count):
        run(source, name)
    if warm:
        spent = process_time_ns() - cpu
        print(perf_counter_ns() - start, spent)


def main():
    _, name, repetitions, *mode = sys.argv
    if mode and mode != ['warm']:
        raise ValueError('Expected optional warm mode.')
    count = int(repetitions)
    if name not in expected or count < 1:
        raise ValueError('Invalid workload or count.')
    # Recompile the same bytes in fresh globals each time. Imported modules stay warm.
    source = Path(__file__).with_name(name + '.py').read_bytes()
    if name in ('plot', 'line'):
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as directory, chdir(directory):
            batch(source, name, count, bool(mode))
    else:
        batch(source, name, count, bool(mode))


if __name__ == '__main__':
    main()
