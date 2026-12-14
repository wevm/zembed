<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/zembed-white.svg">
    <img alt="zembed" src=".github/assets/zembed.svg" width="240">
  </picture>
</h1>

<p align="center">An embeddable OS for agent harnesses.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zembed/uphill/main/badges/score.svg"></a>
</p>

## Overview

This proposal puts an agent's tools and programs in one workspace, natively or in WebAssembly. The harness registers programs and tools, grants resource access and sets a budget that each job shares with its children.

Start with [file tools](specs/034-volume/) alone or add [JavaScript and TypeScript](specs/018-cells/), the psh shell or Python. The [program examples](https://github.com/wevm/zembed/tree/feat/os-javascript#programs) distinguish the first JavaScript implementation from proposed APIs.

## Quick Prompt

```txt
Use https://github.com/wevm/zembed#readme to run a shell command and read its output file with Os.
```

## Usage

```ts
// Proposed API. Give the shell and the file tools one private workspace.
import { Os } from 'zembed'
import { psh } from 'zembed/programs'
import { files } from 'zembed/tools'

const os = await Os.create({
  files: { '/work/names.txt': 'Zoe\nAda\n' },
  programs: [psh()],
  tools: [files()],
})

try {
  const result = await os.psh.exec({ source: 'sort names.txt > sorted.txt' })
  if (result.status !== 'exited' || result.code !== 0) throw new Error(result.stderr)

  const { text } = await os.files.read({ path: 'sorted.txt' })
  console.log(text) // "Ada\nZoe\n"
} finally {
  await os.close()
}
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

[OS design](specs/033-kernel/) · [Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
