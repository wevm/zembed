"""Fixtures for direct registry calls outside the cooperative job adapter."""
import grp
import os
from pathlib import Path
import pwd
import re
import stat


rows = b''.join(b'row-%04d\n' % i for i in range(1024))
delta = b'--- item\n+++ item\n@@ -1,3 +1,4 @@\n first\n-old\n+new\n+extra\n last\n'


def cases():
    # The registry prints supplied facts. Account and system queries precede the run.
    uid, gid = os.geteuid(), os.getegid()
    user = pwd.getpwuid(uid).pw_name
    groups = dict.fromkeys([gid, *os.getgroups()])
    labels = [f'{g}({grp.getgrgid(g).gr_name})' for g in groups]
    identity = f'uid={uid}({user}) gid={labels[0]} groups={",".join(labels)}'
    facts = {
        'hostname': os.uname().nodename,
        'id': identity,
        'nproc': str(len(os.sched_getaffinity(0))),
        'uname': os.uname().sysname,
        'whoami': user,
    }
    for name, value in facts.items():
        yield name, [value], b'', [name]
    yield 'which', ['cat', 'sort', 'wc'], b'', ['which', 'cat', 'sort', 'wc']
    yield 'fd', ['report'], b'', ['fdfind', '--threads', '1', '--no-ignore', 'report']
    yield 'tree', [], b'', ['tree', '--charset=ASCII']
    for name, args, data in [
        ('chmod', ['640', 'item'], b''),
        ('git', ['hash-object', '--stdin'], rows),
        ('ln', ['-s', 'dest', 'item'], b''),
        ('mkdir', ['item'], b''),
        ('mktemp', ['-d', 'work.XXXXXX'], b''),
        ('patch', ['item'], delta),
        ('readlink', ['item'], b''),
        ('rmdir', ['item'], b''),
        ('shuf', [], rows),
        ('uuidgen', ['-r'], b''),
    ]:
        yield name, args, data, [name, *args]


def setup(name):
    item = Path('item')
    if name == 'chmod':
        item.write_bytes(rows)
        item.chmod(0o600)
    elif name in ('fd', 'tree'):
        Path('docs').mkdir()
        for path in ('docs/report.txt', 'docs/notes', 'Report.csv', '.report', 'index'):
            Path(path).touch()
    elif name == 'patch':
        item.write_bytes(b'first\nold\nlast\n')
    elif name == 'readlink':
        item.symlink_to('dest')
    elif name == 'rmdir':
        item.mkdir()


def check(name, stdout):
    def require(ok):
        if not ok:
            raise ValueError((name, 'invalid output or fixture', stdout[:100]))

    item = Path('item')
    if name == 'chmod':
        require(stat.S_IMODE(item.lstat().st_mode) == 0o640 and item.read_bytes() == rows)
    elif name == 'ln':
        require(os.readlink(item) == 'dest')
    elif name == 'mkdir':
        require(stat.S_ISDIR(item.lstat().st_mode) and not os.listdir(item))
    elif name == 'mktemp':
        require(re.fullmatch(rb'work\.[a-zA-Z0-9]{6}\n', stdout))
        path = stdout[:-1].decode('ascii')
        require(os.listdir() == [path] and not os.listdir(path))
        require(os.lstat(path).st_mode == stat.S_IFDIR | 0o700)
        return b'work.XXXXXX\n'
    elif name == 'patch':
        require(os.listdir() == ['item'] and item.read_bytes() == b'first\nnew\nextra\nlast\n')
    elif name == 'rmdir':
        require(not os.listdir())
    elif name == 'shuf':
        require(stdout != rows and b''.join(sorted(stdout.splitlines(True))) == rows)
        return rows
    elif name == 'uuidgen':
        pattern = rb'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\n'
        require(re.fullmatch(pattern, stdout))
        return b'uuid-v4\n'
    return stdout
