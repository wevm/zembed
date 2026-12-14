"""Run the pinned Nanocode simulator with and without additional mount checks."""

import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess as sp
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
PIN = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'


def splice(path, old, new):
    source = path.read_text()
    if source.count(old) != 1:
        raise ValueError(f'expected one {old!r} in {path}')
    path.write_text(source.replace(old, new))


def overlay(tree):
    adapter = ROOT / 'adapters/nanocode'
    crate = tree / 'bin/zembed-nanocode'
    shutil.copytree(adapter / 'src', crate / 'src')
    manifest = (adapter / 'Cargo.toml').read_text()
    rust = f'zembed = {{ path = "{ROOT / "bindings/rust"}" }}'
    package = manifest[manifest.index('[package]'):manifest.index('[workspace.lints.rust]')]
    (crate / 'Cargo.toml').write_text(package)
    splice(crate / 'Cargo.toml', 'zembed.workspace = true', rust)
    sim = tree / 'bin/nanocode-sim'
    splice(sim / 'Cargo.toml', '[lints]',
           rust + '\nzembed-nanocode = { path = "../zembed-nanocode", features = ["sqlite"] }\n\n[lints]')
    src = sim / 'src'
    splice(src / 'main.rs', 'mod agents;', 'mod mounts;\nmod agents;')
    main = 'fn main() -> ExitCode {'
    for name in ('loss', 'cost'):
        splice(src / 'main.rs', main, main + f'''
    if let Ok(mode) = std::env::var("MOUNT_{name.upper()}") {{
        return match workspacestack::{name}(&mode) {{
            Ok(()) => ExitCode::SUCCESS,
            Err(message) => {{ eprintln!("{{message}}"); ExitCode::FAILURE }}
        }};
    }}''')
    for name in ('stack', 'crash', 'mounts', 'loss', 'cost'):
        destination = 'mounts.rs' if name == 'mounts' else f'mount_{name}.rs'
        shutil.copy(HERE / f'{name}.rs', src / destination)
    stack = src / 'workspacestack.rs'
    crash = src / 'workspacecrash.rs'
    original = stack.read_text()
    start = original.index('Workspace::start(Config {')
    end = original.index(';\n    let built =', start)
    with stack.open('a') as out:
        out.write('\nfn runtime(store: Arc<dyn Store>) -> Result<Workspace, String> {\n')
        out.write('    let seed = 0;\n    ' + original[start:end].removesuffix('?') + '\n}\n')
    for path, name in ((stack, 'stack'), (stack, 'cost'), (stack, 'loss'), (crash, 'crash')):
        with path.open('a') as out:
            out.write(f'\ninclude!("mount_{name}.rs");\n')
    loop = '        for op in 0..ops {'
    probe = 'let mounts = crate::mounts::Probe::new(store.clone(), STORE_KEY, CAPS)?;'
    splice(stack, loop, f'        {probe}\n' + loop)
    check = 'agrees(&stack.files, &model, &format!("op {op}"), &mut digest).await?;'
    splice(stack, check, check + '\n            mounted_step(&mounts, op, &model)?;')
    last = 'agrees(&stack.files, &model, "at the last restart", &mut digest).await'
    finish = 'drop(stack);\n        mounted_finish(mounts, seed, &store, &hand)'
    splice(stack, last, last + '?;\n        ' + finish)
    reopen = 'let files = one(open(Dying::new(inner, None)), rng)??;\n    let mut again ='
    splice(crash, reopen, reopen.replace('inner,', 'inner.clone(),'))
    end = '    Ok(())\n}\n\nstruct Writer {'
    splice(crash, end, end.replace('Ok(())', 'mounted_crash(inner, &contents, planned)'))


def build(tree, mounted):
    args = ['cargo', 'build', '--offline', '--manifest-path', tree / 'Cargo.toml',
            '-p', 'nanocode-sim', '-j3']
    if not mounted:
        args.append('--locked')
    sp.run(args, check=True, cwd=ROOT, env=dict(os.environ, CARGO_PROFILE_DEV_DEBUG='0',
                                             CARGO_PROFILE_DEV_INCREMENTAL='false'))
    target = tree / ('mounted' if mounted else 'baseline')
    shutil.copy(tree / 'target/debug/nanocode-sim', target)


def prepare(nano, tree):
    git = ['git', '-C', nano]
    if sp.check_output(git + ['rev-parse', 'HEAD'], text=True).strip() != PIN:
        raise ValueError(f'expected Nanocode {PIN}')
    tree.mkdir(mode=0o700)
    with sp.Popen(git + ['archive', PIN], stdout=sp.PIPE) as archive:
        sp.run(['tar', 'xf', '-', '-C', tree], stdin=archive.stdout, check=True)
        if archive.wait():
            raise ValueError('archive failed')
    build(tree, False)
    overlay(tree)
    build(tree, True)


def loss(tree):
    for cut in ('receipt', 'ack', 'pending', 'live'):
        with tempfile.TemporaryDirectory(dir=tree) as run:
            env = dict(os.environ, MOUNT_RUN=run, MOUNT_LOSS=cut)
            marker = b'LIVE\n' if cut == 'live' else b'CUT\n'
            with sp.Popen([tree / 'mounted'], cwd=tree, env=env,
                          stdin=sp.PIPE, stdout=sp.PIPE) as child:
                try:
                    ready, _, _ = select.select([child.stdout], [], [], 30)
                    if not ready or os.read(child.stdout.fileno(), 64) != marker:
                        raise RuntimeError(f'{cut}: missing publication marker')
                    if cut == 'live':
                        # Serialize the two hosts. Only the SDK process reopens SQLite.
                        env['MOUNT_LOSS'] = 'takeover'
                        sp.run([tree / 'mounted'], cwd=tree, env=env, check=True, timeout=30)
                        child.communicate(input=b'X', timeout=30)
                        if child.returncode:
                            raise RuntimeError(f'live: runtime exited {child.returncode}')
                        print('live handoff read X and wrote Y after cross-process takeover')
                        continue
                finally:
                    if child.poll() is None:
                        child.kill()
                if child.wait(timeout=10) != -signal.SIGKILL:
                    raise RuntimeError(f'{cut}: publisher survived')
            env['MOUNT_LOSS'] = 'recover-' + cut
            sp.run([tree / 'mounted'], cwd=tree, env=env, check=True, timeout=30)
            print(cut, 'recovered after SIGKILL')


def compare(tree, seeds):
    for case in ('stack', 'crash'):
        traces = []
        for name in ('baseline', 'mounted'):
            binary = tree / name
            log = tree / f'{case}-{name}'
            args = ['/usr/bin/time', '-f', '%e wall %U user %S system %M KiB', binary,
                    '--scenario', f'workspace_{case}', '--seeds', f'0..{seeds}',
                    '--twice', '--verbose', '--jobs', '1']
            with tempfile.TemporaryDirectory(dir=tree) as run:
                result = sp.run(args, cwd=tree, env=dict(os.environ, MOUNT_RUN=run),
                                capture_output=True, text=True, timeout=900)
            log.write_text(result.stdout + result.stderr)
            if result.returncode:
                raise RuntimeError(f'{log}: {result.stderr[-1000:]} {result.stdout[-1000:]}')
            trace = result.stdout.splitlines()
            if len(re.findall(r'^seed \d+ digest ', result.stdout, re.M)) != seeds:
                raise ValueError(f'missing seeds in {log}')
            traces.append(trace)
            print(case, name, binary.stat().st_size, 'bytes', result.stderr.splitlines()[-1])
        if traces[0] != traces[1]:
            raise ValueError(f'{case}: simulator output changed')
        rows = re.findall(r'^MOUNT (\w+) gates=(\d+)(?: plan=(\d))?$', result.stderr, re.M)
        if not rows or rows[::2] != rows[1::2] or any(row[0] != case for row in rows):
            raise ValueError(f'{case}: missing or divergent mount checks')
        if case == 'stack':
            ops = re.findall(r' digest \w+ ops=(\d+)', result.stdout)
            # Four reads per step and five distinct final effects each produce two gates.
            if len(ops) != seeds or [int(row[1]) for row in rows[::2]] != [
                    8 * int(count) + 10 for count in ops]:
                raise ValueError('skipped a stack effect')
        if case == 'crash':
            plans = re.findall(r' crash=\w+ commits=\d+ at=\d+ plan=(\d)', result.stdout)
            if [row[2] for row in rows[::2]] != plans or set(plans) != {'1', '2'}:
                raise ValueError('missing crash coverage')
            print('before', plans.count('1'), 'after', plans.count('2'))
        print(case, 'gates per pass', sum(int(row[1]) for row in rows[::2]))


if __name__ == '__main__':
    scratch = Path(sys.argv[2]).resolve()
    prepare(Path(sys.argv[1]).resolve(), scratch)
    loss(scratch)
    compare(scratch, 16)
