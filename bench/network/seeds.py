"""Run the pinned Nanocode simulator's two Git scenarios without the SQL-dependent CLI."""

import os
import subprocess as sp
import tempfile
from pathlib import Path

from build import nano, pin, root, target


git = ['git', '-C', nano]
if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin:
    raise SystemExit(f'Expected Nanocode at {pin}')
sp.run([*git, 'diff', '--quiet', 'HEAD'], check=True)

# Use only the dependencies of the two judges and the simulation host.
manifest = (nano / 'Cargo.toml').read_text()
patches = manifest.split('[patch.crates-io]')[1].split('\n[')[0]
core = nano / 'crates/core'
deps = ['bytes', 'compression', 'digest', 'platform', 'python', 'shell', 'sync', 'sys',
        'trace', 'workspace-fs']
with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
    # Rustup must select the project toolchain outside the repository too.
    (Path(tmp) / 'rust-toolchain.toml').write_bytes((root / 'rust-toolchain.toml').read_bytes())
    path = Path(tmp) / 'Cargo.toml'
    path.write_text(f'''[workspace]
[package]
name = "network-seeds"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "network-seeds"
path = "{root}/tests/network/seeds.rs"
[dependencies]
nanocode-code-mode-engine = {{ path = "{nano}/crates/runtime/code-mode-engine" }}
nanocode-durability-core = {{ path = "{core}/durability" }}
serde_json = {{ path = "{nano}/crates/patches/serde_json" }}
''' + ''.join(f'nanocode-{name} = {{ path = "{core}/{name}" }}\n' for name in deps) +
                    '[patch.crates-io]\n' + patches.replace('"crates/', f'"{nano}/crates/'))
    env = {key: os.environ[key] for key in ('HOME', 'PATH')}
    env.update(CARGO_INCREMENTAL='0', CARGO_PROFILE_DEV_DEBUG='0', TMPDIR=tmp)
    print(f'Nanocode {pin}', flush=True)
    sp.run(['cargo', 'run', '--offline', '--quiet', '-j2', '--manifest-path', path,
            '--target-dir', target, '--config', 'source.crates-io.replace-with="vendor"',
            '--config', f'source.vendor.directory="{nano}/vendor/cargo"'], cwd=tmp,
           env=env, check=True)
