"""Build Nanocode's hand_router scenario offline, outside both checkouts."""

from pathlib import Path
import subprocess as sp

here = Path(__file__).resolve().parent
nano = here.parents[3] / 'nano'
out = nano.parent / 'router-build'
pin = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'
git = ['git', '-C', nano]
if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin:
    raise SystemExit(f'Expected Nanocode at {pin}')
if sp.check_output([*git, 'status', '--porcelain']):
    raise SystemExit('Expected a clean Nanocode checkout')

patches = (nano / 'Cargo.toml').read_text().split('[patch.crates-io]')[1].split('\n[')[0]
out.mkdir(exist_ok=True)
(out / 'Cargo.toml').write_text(f'''[workspace]
[package]
name = "hand-router"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "hand-router"
path = "{here}/main.rs"
[dependencies]
nanocode-code-mode = {{ path = "{nano}/crates/runtime/code-mode" }}
nanocode-hands = {{ path = "{nano}/crates/runtime/hands" }}
nanocode-shell = {{ path = "{nano}/crates/core/shell" }}
nanocode-sync = {{ path = "{nano}/crates/core/sync" }}
serde_json = {{ version = "1.0.149", features = ["float_roundtrip", "raw_value"] }}
[patch.crates-io]
{patches.replace('"crates/', f'"{nano}/crates/')}
''')
sp.run(['cargo', 'build', '--offline', '--quiet', '--jobs', '2', '--target-dir', out / 'target',
        '--config', 'source.crates-io.replace-with="vendor"',
        '--config', f'source.vendor.directory="{nano}/vendor/cargo"'], cwd=out, check=True)
print(out / 'target/debug/hand-router')
