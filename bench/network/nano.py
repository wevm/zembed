"""Build Nanocode with the local Rust SDK and its locked serde dependencies offline."""

from pathlib import Path
import shutil
import subprocess as sp
import tempfile

from build import nano, pin, root, target


def build():
    git = ['git', '-C', nano]
    if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin:
        raise SystemExit(f'Expected Nanocode at {pin}')
    sp.run([*git, 'diff', '--quiet', 'HEAD'], check=True)
    core = nano / 'crates/core'
    # The standalone judge links one rlib per crate. Keep this SDK feature set separate.
    output = target / 'durable'
    with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
        manifest = Path(tmp) / 'Cargo.toml'
        shutil.copyfile(root / 'Cargo.lock', manifest.with_name('Cargo.lock'))
        # Keep the SDK's registry crates. Only Nanocode's platform crates need vendor paths.
        vendor = ''.join(f'{p.name} = {{ path = "{p}" }}\n'
                         for p in sorted((nano / 'vendor/cargo').iterdir()) if p.is_dir())
        manifest.write_text(f'''[workspace]
[package]
name = "nano"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "nano"
path = "{root}/bench/network/nano.rs"
[dependencies]
nanocode-sync = {{ path = "{core}/sync" }}
nanocode-shell = {{ path = "{core}/shell" }}
zembed = {{ path = "{root}/bindings/rust", features = ["sqlite"] }}
serde_json = "1"
[patch.crates-io]
rustls-pki-types = {{ path = "{nano}/crates/patches/rustls-pki-types" }}
{vendor}''')
        sp.run(['cargo', 'build', '--release', '--offline', '--quiet', '--manifest-path', manifest,
                '--target-dir', output], check=True)
    return output / 'release/nano'


if __name__ == '__main__':
    print(build())
