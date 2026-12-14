"""Wrap the pinned simulator's one wire call, leaving its Git judge and server intact."""

import os
import sqlite3
import subprocess as sp
import tempfile
from pathlib import Path

from build import nano, reference, root, target

reference()
sp.run(['cargo', 'build', '--offline', '--locked', '--features', 'sqlite', '--lib'], check=True)
source = (nano / 'bin/nanocode-sim/src/gitremote.rs').read_text()
call = 'self.0.handle(&request)'
if source.count(call) != 1:
    raise SystemExit('Expected one Git server call')

with tempfile.TemporaryDirectory(dir=target) as tmp:
    path = Path(tmp)
    wire = path / 'gitremote.rs'
    wire.write_text(source.replace(call, f'crate::exchange(&request, || {call})'))
    libs = target / 'release'
    args = ['rustc', '--edition=2024', 'tests/network/gate.rs', '-o', path / 'gate',
            '--extern', 'zembed=target/debug/libzembed.rlib']
    for directory in [libs, root / 'target/debug']:
        for name in ['out', 'deps']:
            args.extend(f'-Ldependency={p}' for p in directory.rglob(name) if p.is_dir())
    for name in ['bytes', 'compression', 'digest', 'shell', 'sync']:
        crate = f'nanocode_{name}'
        library, = libs.rglob(f'lib{crate}-*.rlib')
        args.extend(['--extern', f'{crate}={library}'])
    sp.run(args, env=dict(os.environ, GIT_REMOTE=str(wire)), check=True)
    db = path / 'ledger.db'
    sp.run([path / 'gate', db], env={'LC_ALL': 'C'}, timeout=120, check=True)
    with sqlite3.connect(db) as journal:
        owners, used = journal.execute('SELECT count(*), sum(used) FROM zembed_net_owners').fetchone()
        rows, saved = journal.execute('SELECT count(*), count(outcome) FROM zembed_net_hops').fetchone()
        if owners != 200 or used != rows or saved != rows:
            raise SystemExit('Incomplete ledger')
