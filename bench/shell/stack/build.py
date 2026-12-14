"""Build Nanocode's workspace_stack and a separate trace of its Bash calls."""

import os
from pathlib import Path
import subprocess as sp

here = Path(__file__).resolve().parent
root = here.parents[2]
nano = root.parent / 'nano'
pin = '3bd6e6f9e1b4343e962145e738f57ea18c12ac04'
out = root / '.zig-cache/workspace-stack'
git = ['git', '-C', nano]
if sp.check_output([*git, 'rev-parse', 'HEAD'], text=True).strip() != pin:
    raise SystemExit(f'Expected Nanocode at {pin}')
if sp.check_output([*git, 'status', '--porcelain']):
    raise SystemExit('Expected a clean Nanocode checkout')

out.mkdir(parents=True, exist_ok=True)
sim = nano / 'bin/nanocode-sim/src'
driver = (sim / 'workspacestack.rs').read_text()

# The simulator updates its model while it generates the script. Snapshot it first.
hooks = {
    'let mut lines = Vec::new();': '''
        let mut before = BTreeMap::new();
        before.insert(".keep", "");
        for (path, bytes) in &model {
            before.insert(path.as_str(), std::str::from_utf8(bytes).unwrap());
        }
        let before = json!(before);
        let call = |route: &str, source: &str| {
            println!("{}", json!({"seed": seed, "op": op, "route": route,
                                  "source": source, "before": before}));
        };
        let mut lines = Vec::new();''',
    '0 => stack.host.call(BASH, input, context).await,': '''0 => {
        call("direct", input[SCRIPT].as_str().unwrap());
        stack.host.call(BASH, input, context).await
    },''',
    'stats.routed += 1;': '''stats.routed += 1;
        call("routed", input[SCRIPT].as_str().unwrap());''',
    'let sent = auto(': 'call("hand", &built); let sent = auto(',
    'if !text(&sent).contains': '''
        println!("{}", json!({"success": sent.success, "output": text(&sent)}));
        if !text(&sent).contains''',
    'auto(&stack.router, json!({SCRIPT: script}), context)': '''
        call("auto", &script);
        auto(&stack.router, json!({SCRIPT: script}), context)''',
    'stats.scripts += 1;': '''stats.scripts += 1;
        println!("{}", json!({"success": output.success, "output": text(&output)}));''',
}
for marker, hook in hooks.items():
    if driver.count(marker) != 1:
        raise SystemExit(f'Expected one {marker!r} in workspacestack.rs')
    driver = driver.replace(marker, hook)
(out / 'trace.rs').write_text(driver)
(out / 'capture.rs').write_text((here / 'main.rs').read_text().replace(
    'concat!(env!("SIM"), "/workspacestack.rs")', '"trace.rs"'))

patches = (nano / 'Cargo.toml').read_text().split('[patch.crates-io]')[1].split('\n[')[0]
crates = nano / 'crates'
(out / 'Cargo.toml').write_text(f'''[workspace]
[package]
name = "workspace-stack"
version = "0.0.0"
edition = "2024"
[[bin]]
name = "workspace-stack"
path = "{here}/main.rs"
[[bin]]
name = "capture"
path = "capture.rs"
[profile.dev]
debug = 0
[dependencies]
nanocode-backend-claude = {{ path = "{crates}/backends/claude" }}
nanocode-code-mode = {{ path = "{crates}/runtime/code-mode" }}
nanocode-durability-core = {{ path = "{crates}/core/durability" }}
nanocode-hands = {{ path = "{crates}/runtime/hands" }}
nanocode-platform = {{ path = "{crates}/core/platform" }}
nanocode-python = {{ path = "{crates}/core/python" }}
nanocode-shell = {{ path = "{crates}/core/shell" }}
nanocode-sync = {{ path = "{crates}/core/sync" }}
nanocode-workspace = {{ path = "{crates}/runtime/workspace" }}
nanocode-workspace-fs = {{ path = "{crates}/core/workspace-fs", features = ["shell"] }}
serde_json = {{ version = "1.0.149", features = ["float_roundtrip", "raw_value"] }}
[patch.crates-io]
{patches.replace('"crates/', f'"{nano}/crates/')}
''')
sp.run(['cargo', 'build', '--offline', '--quiet', '-j2', '--target-dir', out / 'target',
        '--config', 'source.crates-io.replace-with="vendor"',
        '--config', f'source.vendor.directory="{nano}/vendor/cargo"'], cwd=out, check=True,
       env={**os.environ, 'SIM': str(sim)})
