"""Build both private shell probes outside the checkouts."""
from pathlib import Path
import shlex
import subprocess as sp

here = Path(__file__).resolve().parent
root = here.parents[2]
nano = root.parent / 'nano'
out = root.parent / 'shell-gates'
out.mkdir(exist_ok=True)
git = ['git', '-C', nano]
pin = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'
if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin or sp.check_output(
        [*git, 'status', '--porcelain']):
    raise SystemExit(f'Expected clean Nanocode at {pin}')

# Reuse only the patch table and profiles for psh-utils and RustPython at this pin.
lines = (nano / 'Cargo.toml').read_text().splitlines()
settings = '\n'.join(lines[256:291] + lines[317:325] + lines[448:508])
(out / 'Cargo.toml').write_text(f'''[workspace]
[package]
name = "compare"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "compare"
path = "{here}/main.rs"
[dependencies]
nanocode-python = {{ path = "../nano/crates/core/python" }}
nanocode-shell = {{ path = "../nano/crates/core/shell" }}
nanocode-workspace-fs = {{ path = "../nano/crates/core/workspace-fs" }}
nanocode-sync = {{ path = "../nano/crates/core/sync" }}
{settings.replace('"crates/', '"../nano/crates/')}
''')
sp.run(['cargo', 'build', '--release', '--offline', '-j2', '--config',
        'source.crates-io.replace-with="vendor"', '--config',
        f'source.vendor.directory="{nano}/vendor/cargo"'], cwd=out, check=True)
sp.run(['gcc', '-O2', '-static', here.parent / 'measure.c', '-o', out / 'measure'], check=True)
build = sp.run(['zig', 'build', 'shell-probe', '-Doptimize=ReleaseSafe', '--prefix', out,
                '--verbose'], cwd=root, stderr=sp.PIPE, text=True)
if build.returncode:
    raise SystemExit(build.stderr)
marker = '-Mroot=tools/shell_probe.zig'
line, = [line for line in build.stderr.splitlines() if marker in line]
args = shlex.split(line.removeprefix('info(verbose): '))
args[args.index(marker)] = f'-Mroot={here}/probe.zig'
sp.run([*args[:args.index('--name')], f'-femit-bin={out}/candidate'], cwd=root, check=True)
