<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/zembed-white.svg">
    <img alt="zembed" src=".github/assets/zembed.svg" width="240">
  </picture>
</h1>

<p align="center">An embeddable sandbox for agent harnesses.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zembed/uphill/main/badges/score.svg"></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#tools">Tools</a> · <a href="COMPARISON.md">Comparison</a>
</p>

## Overview

Zembed is an embeddable sandbox for agents. A sandbox combines [tools](#tools) that let an agent run code, work with files and call [actions](#custom-tools) the application provides.

An application can use the TypeScript, Zig or Rust SDK to register tools, configure the filesystem and [set permissions and resource limits](site/src/content/permissions.md) for each task.

For example, the [JavaScript tool](#javascript) enables **Code Mode**. The agent writes a single script that calls several actions and returns only the result the model needs.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to let an agent run code in my app.
```

## Usage

Create a sandbox and run JavaScript. Each example returns the answer 42.

### TypeScript

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec('text(6 * 7)')
console.log(result.status, result.output)
```

### Zig

```zig
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    var result = try sandbox.js.exec("text(6 * 7)", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}
```

### Rust

```rust
use zembed::Sandbox;

let sandbox = Sandbox::new()?;
let result = sandbox.js.exec("text(6 * 7)").await?;
println!("{:?}", result.output);
```

## Installation

The three SDKs share one [release](https://github.com/wevm/zembed/releases). The [TypeScript example](bindings/ts/examples/hello.ts) uses `await using` (Node.js 24+). [Zig](examples/hello.zig) and [Rust](bindings/rust/examples/sandbox.rs) require Zig 0.17.1 on `PATH`.

```sh
# TypeScript.
npm install zembed

# Zig. Import the dependency's `sdk` module in build.zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed
```

## Tools

✅ Included by default · 🔌 Register in the application · 🚧 Planned

| Tool | Purpose | Status |
| :--- | :--- | :---: |
| [JavaScript](#javascript) | Run code and call other tools | ✅ |
| [Filesystem](#filesystem) | Share private files across runs | ✅ |
| [Custom tools](#custom-tools) | Expose application actions | 🔌 |
| [Shell](#shell) | Combine commands with pipes and redirection | 🚧 |
| [Python](#python) | Run Python scripts | 🚧 |

### JavaScript

Run JavaScript or erasable TypeScript with fresh globals, or keep bindings across turns in a [session](site/src/content/sessions.md). A script can [delegate to another script](site/src/content/tools.md#delegate-to-a-fresh-javascript-cell) without granting it more permissions or a separate budget.

[Compare JavaScript engines](COMPARISON.md#javascript)

### Filesystem

The application and its scripts share a private `/work` directory. The application can [read and edit files](bindings/ts/examples/files.ts) without starting an interpreter.

[Compare filesystems](COMPARISON.md#filesystem)

### Custom tools

Expose selected actions to the agent, such as a price lookup. The application and guest can [call the same action](bindings/ts/examples/os.ts).

### Shell

The [shell design](specs/shell/000-overview/README.md) covers commands that read files, pipe output to other commands and write results back to the workspace.

### Python

The [Python design](specs/python/000-overview/README.md) targets scripts that run inside the sandbox without a host Python installation.

## Tests

Run `zig build test` from the root for every test in [Verify](.github/workflows/verify.yml). Use Zig 0.17.1, wasm-opt, Node 24, npm, pnpm, Git and Rust with rustup, Clippy and rustfmt. Zig fetches the pinned compiler suites and installs the SDK dependencies.

```sh
# Select a language, a concern across languages, or one group.
zig build test:rust
zig build test:simulation
zig build test:crash
zig build --help
```

Combine groups in one command, such as `zig build test:zig test:ts`. Zig runs shared steps once. [Nightly](.github/workflows/nightly.yml) runs the deeper model, mutation and fuzz checks separately.

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
