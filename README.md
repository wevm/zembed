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

| Tool | Purpose | Status |
| :--- | :--- | :---: |
| [JavaScript](#javascript) | Run code and call other tools | ✅ |
| [Filesystem](#filesystem) | Share private files across runs | ✅ |
| [Custom tools](#custom-tools) | Expose application actions | 🔌 |
| [Shell](specs/shell/000-overview/README.md) | Combine commands with pipes and redirection | 🚧 |
| [Python](specs/python/000-overview/README.md) | Run Python scripts | 🚧 |

✅ Included by default · 🔌 Register in the application · 🚧 Planned

### JavaScript

Run JavaScript or erasable TypeScript with fresh globals, or keep bindings across turns in a [session](site/src/content/sessions.md). A script can [delegate to another script](site/src/content/tools.md#delegate-to-a-fresh-javascript-cell) without granting it more permissions or a separate budget.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec('const price: number = 21; text(price * 2)')
console.log(result.output)
```

[Compare JavaScript engines](COMPARISON.md#javascript)

### Filesystem

The application and its scripts share a private `/work` directory. The application can [read and edit files](bindings/ts/examples/files.ts) without starting an interpreter.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
await sandbox.fs.writeText({ path: 'price.txt', text: '21' })
const file = await sandbox.fs.readText({ path: 'price.txt' })
console.log(file.text)
```

[Compare filesystems](COMPARISON.md#filesystem)

### Custom tools

Expose selected actions to the agent, such as a price lookup. The application and guest can [call the same action](bindings/ts/examples/os.ts).

```ts
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

const result = await sandbox.js.exec('text(await sandbox.market.price())')
console.log(result.output)
```

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
