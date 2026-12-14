"""Build the network reference from the pinned local Nanocode checkout."""

from pathlib import Path
import subprocess as sp
import tempfile

root = Path(__file__).resolve().parents[2]
nano = root.parent / 'nano'
pin = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'
target = root / '.zig-cache/network'


def reference():
    git = ['git', '-C', nano]
    if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin:
        raise SystemExit(f'Expected Nanocode at {pin}')
    sp.run([*git, 'diff', '--quiet', 'HEAD'], check=True)
    # Resolve only the shell and its executor against Nanocode's vendored crates.
    core = nano / 'crates/core'
    patches = (nano / 'Cargo.toml').read_text().split('[patch.crates-io]')[1].split('\n[')[0]
    with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
        manifest = Path(tmp) / 'Cargo.toml'
        manifest.write_text(f'''[workspace]
[package]
name = "reference"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "reference"
path = "{root}/bench/network/reference.rs"
[dependencies]
nanocode-sync = {{ path = "{core}/sync" }}
nanocode-shell = {{ path = "{core}/shell" }}
[patch.crates-io]
{patches.replace('"crates/', f'"{nano}/crates/')}
''')
        sp.run(['cargo', 'build', '--release', '--offline', '--quiet', '--manifest-path', manifest,
                '--target-dir', target, '--config', 'source.crates-io.replace-with="vendor"',
                '--config', f'source.vendor.directory="{nano}/vendor/cargo"'], check=True)
    return target / 'release/reference'


if __name__ == '__main__':
    print(reference())
