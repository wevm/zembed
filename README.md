<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/zembed-white.svg">
    <img alt="zembed" src=".github/assets/zembed.svg" width="240">
  </picture>
</h1>

<p align="center">An embeddable OS for agents.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zembed/uphill/main/badges/score.svg"></a>
</p>

## Overview

In the [proposed `Os` API](specs/README.md#proposed-os-contracts), an agent’s tools and programs share one filesystem. When a tool edits `config.json`, both `cat` and a JavaScript validator read the new file. The host chooses which programs can run and sets permissions and a budget for the whole job.

**JavaScript is the first runtime.** The current SDK runs JavaScript and TypeScript in [cells](specs/018-cells/) on native hosts and WebAssembly. The host can pause a cell mid-loop, save it and resume it in another process.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme. Show how to run a cell with one tool and a work limit.
```

## Usage

```ts
// Run a cell with one tool.
import { Runtime } from 'zembed'

const runtime = await Runtime.create({
  lib: ['node'],
  limits: { maxChecks: 1000 },
  sandbox: {},
  tools: { greet: (name) => `Hello, ${name}!` },
})
const result = await runtime.run({ source: `text(await tools.greet('Ada'))` })
console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]
```

## Installation

The [TypeScript](bindings/ts/examples/basic.ts), [Zig](examples/sdk.zig) and [Rust](bindings/rust/examples/cell.rs) SDKs share one [release](https://github.com/wevm/zembed/releases). Zig and Rust require Zig 0.17.1 on `PATH`.

```sh
# Install the TypeScript SDK.
npm install zembed

# Zig. Import the dependency's `sdk` module in build.zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Add the Rust crate.
cargo add --git https://github.com/wevm/zembed zembed
```

---

[OS design](specs/033-kernel/) · [JavaScript setup](docs/javascript.md) · [Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
