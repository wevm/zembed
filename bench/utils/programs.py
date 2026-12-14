"""Compare fresh utility processes on one Linux CPU, including command startup."""
import csv
import gzip
import io
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import zipfile

import extra


rows = b''.join(f'{i * 157 % 512:04}\tword\n'.encode() for i in range(512))
binary = bytes(range(256)) * 32
left = b'a 1\nb 2\nd 4\n'
right = b'a x\nc y\nd z\n'
busy = set('''awk basename cat cut dirname echo egrep env expand expr false fgrep find
fold grep head md5sum paste printf rev sed seq sha1sum sha256sum sha512sum sort tac
tail tee tr true uniq wc yes cp mv rm touch truncate sleep cmp ls stat printenv gzip
gunzip zcat strings hexdump tar unzip base64 base32 cksum comm date dd diff du factor
nl od tsort unexpand xargs xxd chmod ln mkdir mktemp patch readlink rmdir shuf'''.split())


def cases():
    for name in 'cat head tail rev tac nl sort expand'.split():
        yield name, [], rows
    for name in 'awk gawk mawk nawk'.split():
        yield name, ['{print $2}'], rows
    for name in 'grep egrep fgrep rg'.split():
        yield name, ['-c', '03'], rows
    for name in 'true false env yes'.split():
        yield name, [], b''
    for name in 'cmp comm join'.split():
        yield name, ['a', 'b'], b''
    for name in 'cp mv'.split():
        yield name, ['a', 'out'], b''
    for name in 'tee sponge'.split():
        yield name, ['out'], rows
    for name in 'base32 base64 b2sum cksum md5 md5sum shasum strings gzip'.split():
        yield name, [], binary
    for bits in (1, 224, 256, 384, 512):
        yield f'sha{bits}sum', [], binary
    for name in 'gunzip zcat'.split():
        yield name, [], gzip.compress(binary, mtime=0)
    for name in 'timeout gtimeout'.split():
        yield name, ['1', 'true'], b''
    for name, args in {
        'basename': 'dir/log.txt .txt', 'dirname': 'dir/log.txt', 'echo': 'hello world',
        'expr': '131 + 29', 'factor': '123456', 'numfmt': '--from=iec 32K',
        'date': '-u -d @1700000000 +%F', 'realpath': '-ms /work/a/../b', 'printenv': 'PATH',
        'diff': '-q a b', 'du': '-b a b', 'ls': '-1 b a', 'stat': '-c %n:%s a b',
        'find': 'a b -print', 'rm': '-f a', 'touch': 'out', 'truncate': '-s 0 a',
        'sleep': '0', 'seq': '1 512', 'tar': '-xOf data.tar a', 'unzip': '-p data.zip a',
        'zip': '-q0 - a', 'printf': r'%s\n one two',
    }.items():
        yield name, args.split(), b''
    for name, args in {
        'wc': '-l', 'cut': '-f 2', 'tr': 'word WORD', 'sed': 's/word/text/g',
        'paste': '- -', 'split': '-n l/2/3', 'column': '-t',
    }.items():
        yield name, args.split(), rows
    yield 'uniq', [], b'a\na\nb\nb\n' * 512
    yield 'unexpand', [], b'        line\n' * 256
    yield 'fold', ['-w', '11'], b'abcdefghijklmnop\n' * 256
    yield 'fmt', ['-w', '40'], b'one two three\nfour five\n\n' * 128
    yield 'jq', ['.[]'], b'[31,11,47,59]'
    yield 'envsubst', [], b'${PATH}:$LC_ALL\n' * 128
    yield 'tsort', [], b'a b\nb c\nc d\n'
    yield 'xargs', ['-n', '2', 'echo'], b'one two three four\n'
    yield 'dd', ['status=none'], binary
    yield 'xxd', ['-p'], binary[:2048]
    yield 'od', ['-tx1'], binary[:2048]
    yield 'hexdump', ['-C'], binary[:2048]


def fixtures():
    tar = io.BytesIO()
    with tarfile.open(fileobj=tar, mode='w') as archive:
        member = tarfile.TarInfo('a')
        member.size = len(left)
        archive.addfile(member, io.BytesIO(left))
    zipped = io.BytesIO()
    with zipfile.ZipFile(zipped, 'w') as archive:
        archive.writestr(zipfile.ZipInfo('a'), left)
    return {'a': left, 'b': right, 'data.tar': tar.getvalue(), 'data.zip': zipped.getvalue()}


def check_files(name, files):
    expected = files.copy()
    if name in ('mv', 'rm'):
        del expected['a']
    if name in ('cp', 'mv'):
        expected['out'] = left
    if name in ('tee', 'sponge'):
        expected['out'] = rows
    if name == 'touch':
        expected['out'] = b''
    if name == 'truncate':
        expected['a'] = b''
    if {p.name: p.read_bytes() for p in Path.cwd().iterdir()} != expected:
        raise ValueError(f'{name}: wrong fixture contents')


def normalize(name, subject, data):
    if name == 'gzip':
        if gzip.decompress(data) != binary:
            raise ValueError('bad gzip payload')
        return binary
    if name == 'zip':
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            if archive.namelist() != ['a'] or archive.read('a') != left:
                raise ValueError('bad zip member')
        return left
    if name == 'md5' and subject == 'host':
        if not data.endswith(b'  -\n'):
            raise ValueError(data)
        return data[:-4] + b'\n'
    if name == 'yes' and data != b'y\n' * 8192:
        raise ValueError('bad yes prefix')
    return data


def measure(name, subject, command, source, files):
    with tempfile.TemporaryDirectory(dir=Path.cwd()) as work:
        home = Path.cwd()
        os.chdir(work)
        try:
            if files is None:
                extra.setup(name)
            else:
                for key, value in files.items():
                    Path(key).write_bytes(value)
            with tempfile.NamedTemporaryFile(dir=home) as out:
                source.seek(0)
                result = subprocess.run([launcher, out.name, *command], stdin=source,
                                        capture_output=True, check=True, timeout=10,
                                        env={'LC_ALL': 'C', 'PATH': '/usr/bin'})
                data = out.read()
            if files is None:
                data = extra.check(name, data)
            else:
                check_files(name, files)
        finally:
            os.chdir(home)
    code, wall, cpu, rss, faults = map(int, result.stdout.split())
    expected = int(name in ('false', 'cmp', 'diff'))
    if name == 'yes':
        expected = 125 if subject in ('zembed', 'standard') else -signal.SIGXFSZ
    if code != expected or result.stderr or min(wall, cpu, rss, faults) <= 0:
        raise ValueError((command, result.stdout, result.stderr[:300]))
    stats = code, wall, cpu, rss, Path(command[0]).stat().st_size, faults
    return normalize(name, subject, data), stats


def commands(name, args, host):
    path = shutil.which(host[0], path='/usr/bin:/usr/local/bin')
    if not path:
        raise FileNotFoundError(host[0])
    yield 'host', [path, *host[1:]]
    if name in busy:
        yield 'busybox', ['/usr/bin/busybox', name, *args]
    yield 'zembed', [str(driver), name, *args]
    yield 'standard', [str(standard), name, *args]


def run():
    core, = os.sched_getaffinity(0)
    registry = subprocess.run([driver], capture_output=True, check=True, text=True).stderr
    if subprocess.run([standard], capture_output=True, check=True, text=True).stderr != registry:
        raise ValueError('different entrypoint registries')
    kinds = {name: kind for kind, name in map(str.split, registry.splitlines())}
    aliases = {'md5': ['md5sum'], 'gtimeout': ['timeout'], 'egrep': ['grep', '-E'],
               'fgrep': ['grep', '-F']}
    tasks = [(n, a, d, [*aliases.get(n, [n]), *a]) for n, a, d in cases()]
    tasks.extend(extra.cases())
    names = [task[0] for task in tasks]
    if sorted(names) != sorted(kinds):
        raise ValueError(('registry mismatch', set(names) ^ kinds.keys()))
    files = fixtures()
    writer = csv.writer(sys.stdout, lineterminator='\n')
    writer.writerow('core round slot kind name subject executable stdin_bytes status wall_ns '
                    'cpu_ns rss_kib bytes minor_faults'.split())
    expected = {}
    for turn in range(-1, 12):
        for name, args, data, host in tasks:
            subjects = list(commands(name, args, host))
            first = max(turn, 0) % len(subjects)
            with tempfile.TemporaryFile(dir=Path.cwd()) as source:
                source.write(data)
                for slot, (subject, command) in enumerate(subjects[first:] + subjects[:first]):
                    output, stats = measure(name, subject, command, source,
                                            files if kinds[name] == 'job' else None)
                    if turn < 0 and subject == 'host':
                        expected[name] = output
                    if output != expected[name]:
                        raise ValueError((command, output[:100], expected[name][:100]))
                    if turn >= 0:
                        writer.writerow([core, turn, slot, kinds[name], name, subject,
                                         Path(command[0]).resolve().name, len(data), *stats])


if __name__ == '__main__':
    driver, launcher, standard = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    run()
