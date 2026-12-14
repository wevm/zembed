"""Run with python -I so the guest json.py cannot shadow the standard library."""
import sys

if not sys.flags.isolated:
    sys.exit('Run python -I reference.py WORKLOAD COUNT')

from contextlib import chdir, redirect_stdout
from io import StringIO
from pathlib import Path

expected = {'dot': '42\n', 'group': "{'v': {'a': 7, 'b': 10}}\n",
            'json': '{"a": [2, 5]}\n', 'plot': ''}


def run(source, name):
    namespace = {'__name__': '__main__'}
    with redirect_stdout(StringIO()) as output:
        exec(source, namespace)
    if output.getvalue() != expected[name]:
        raise ValueError((name, output.getvalue()))
    if name == 'plot':
        plt = namespace['plt']
        try:
            line, = plt.gca().lines
            if list(line.get_xdata()) != [0, 1, 2] or list(line.get_ydata()) != [2, 5, 3]:
                raise ValueError('Unexpected line coordinates.')
            path = Path('line.svg')
            svg = path.read_bytes()
            path.unlink()
            if b'<svg' not in svg or b'<path' not in svg or not svg.rstrip().endswith(b'</svg>'):
                raise ValueError('Invalid SVG.')
        finally:
            plt.close('all')


def main():
    _, name, repetitions = sys.argv
    count = int(repetitions)
    if name not in expected or count < 1:
        raise ValueError('Invalid workload or count.')
    # Recompile the same bytes in fresh globals each time. Imported modules stay warm.
    source = Path(__file__).with_name(name + '.py').read_bytes()
    if name == 'plot':
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as directory, chdir(directory):
            for _ in range(count):
                run(source, name)
    else:
        for _ in range(count):
            run(source, name)


if __name__ == '__main__':
    main()
