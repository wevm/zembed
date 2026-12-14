"""Build the live shell comparison from the pinned local Nanocode checkout."""

from pathlib import Path
import shlex
import subprocess as sp
import tempfile

root = Path(__file__).resolve().parents[2]
nano = root.parent / 'nano'
pin = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'
target = root / '.zig-cache/live-shell'


def reference():
    git = ['git', '-C', nano]
    if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin:
        raise SystemExit(f'Expected Nanocode at {pin}')
    sp.run([*git, 'diff', '--quiet', 'HEAD'], check=True)
    # Only resolve the workspace and shell, not unrelated simulator dependencies.
    core = nano / 'crates/core'
    patches = (nano / 'Cargo.toml').read_text().split('[patch.crates-io]')[1].split('\n[')[0]
    with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
        manifest = Path(tmp) / 'Cargo.toml'
        manifest.write_text(f'''[workspace]
[package]
name = "live-shell"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "live-shell"
path = "{root}/bench/shell/live.rs"
[dependencies]
nanocode-sync = {{ path = "{core}/sync" }}
nanocode-shell = {{ path = "{core}/shell" }}
nanocode-workspace-fs = {{ path = "{core}/workspace-fs" }}
psh-classify = {{ path = "{nano}/crates/patches/psh/crates/psh-classify" }}
[patch.crates-io]
{patches.replace('"crates/', f'"{nano}/crates/')}
''')
        sp.run(['cargo', 'build', '--offline', '--quiet', '--manifest-path', manifest,
                '--target-dir', target, '--config', 'source.crates-io.replace-with="vendor"',
                '--config', f'source.vendor.directory="{nano}/vendor/cargo"'], check=True)
    return target / 'debug/live-shell'


def candidate():
    # Use the shell probe's exact SDK dependencies and generated realm image.
    build = sp.run(['zig', 'build', 'shell-probe', '--prefix', target, '--verbose'], cwd=root,
                   stderr=sp.PIPE, text=True)
    if build.returncode:
        raise SystemExit(build.stderr)
    line, = [line for line in build.stderr.splitlines() if '-Mroot=tools/shell_probe.zig' in line]
    args = shlex.split(line.removeprefix('info(verbose): '))
    args[args.index('-Mroot=tools/shell_probe.zig')] = '-Mroot=bench/shell/live.zig'
    binary = target / 'candidate'
    sp.run([*args[:args.index('--name')], f'-femit-bin={binary}'], cwd=root, check=True)
    return binary


if __name__ == '__main__':
    sp.run([reference(), candidate()], check=True, timeout=30)
