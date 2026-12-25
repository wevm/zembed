<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/zembed-white.svg">
    <img alt="zembed" src=".github/assets/zembed.svg" width="240">
  </picture>
</h1>

<p align="center">An embeddable runtime for agent code. Runs JavaScript, shell and Python inside your app, with access only to what you allow.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zembed/uphill/main/badges/score.svg"></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#tools">Tools</a> · <a href="https://zembed.sh">Docs</a> · <a href="COMPARISON.md">Comparison</a>
</p>

## Overview

Zembed is a runtime for agent code that an agent harness embeds in its own process. It starts no host programs. The harness creates a runtime and decides what code inside it can reach.

| A runtime holds | What it decides |
| :--- | :--- |
| [Tools](#tools) | What code can call: JavaScript, files, network and the application's own actions |
| [Files](#filesystem) | A virtual filesystem that the application and its scripts share |
| [Permissions](https://zembed.sh/docs/permissions) | Which paths, variables and hosts the tools reach |
| [Limits](https://zembed.sh/docs/limits) | How much work and memory one run may use |

Code runs in a runtime in two ways. `exec` runs a script to the end. `spawn` lets the harness drive the script and answer the calls the runtime cannot. [Exec and spawn](https://zembed.sh/docs/exec-spawn) shows both on one script.

| | `exec` | `spawn` |
| :--- | :--- | :--- |
| Who drives the run | The runtime, to the end | The harness, with `for await` |
| A tool the runtime supplies | Runs | Runs inside the loop |
| A tool the runtime lacks | Fails the run with `denied` | Returns to the harness as a pending call |
| Snapshot and replay | No | Yes |

For example, the [JavaScript tool](#javascript) enables **Code Mode**. The agent writes one script that calls several tools, and only the result returns to the model.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to let an agent run code in my app.
```

## Usage

Create a runtime and run JavaScript. Each `exec` example returns the answer 42.

### TypeScript

```ts
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
// The script's last expression is its value.
const result = await runtime.js.exec('6 * 7')
if (result.status !== 'ok') throw new Error(`The cell ended ${result.status}.`)
console.log(result.value) // 42
```

### Zig

```zig
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var runtime = try sdk.Runtime.create(init.gpa, init.io, .{});
    defer runtime.deinit();

    // The script's last expression is its value, as JSON text.
    var result = try runtime.js.exec("6 * 7", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.value.?});
}
```

### Rust

```rust
use zembed::Runtime;

let runtime = Runtime::new()?;

// The script's last expression is its value.
let result = runtime.js.exec("6 * 7").await?;
println!("{:?}", result.value); // Some(Number(42))
```

### Swift

```swift
import Zembed

let runtime = try await Runtime.create()

// The script's last expression is its value.
let result = try await runtime.js.exec("6 * 7")
print(result.value!) // 42
```

## Installation

The SDKs share one [release](https://github.com/wevm/zembed/releases). The [TypeScript example](bindings/ts/examples/hello.ts) uses `await using` (Node.js 24+). [Zig](examples/hello.zig) requires Zig 0.17.1 on `PATH`. [Rust](bindings/rust/examples/runtime.rs) at a release tag and [Swift](bindings/swift/Examples/Runtime/main.swift) link the release's prebuilt core. Swift needs Xcode 16 on macOS 14 or iOS 17.

```sh
# TypeScript.
npm install zembed@0.42.0

# Zig.
zig fetch --save git+https://github.com/wevm/zembed.git#v0.42.0

# Rust.
cargo add --git https://github.com/wevm/zembed --tag v0.42.0 zembed

# Swift: add this dependency to Package.swift, then depend on the "Zembed" product.
# .package(url: "https://github.com/wevm/zembed", from: "0.25.12")
```

The TypeScript package loads the WebAssembly module of the runtime core on demand, one per library, Intl choice and shell. Each module compiles once per process, and `Runtime.prefetch` compiles one before the first runtime needs it.

```ts
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

// The module loads once, ahead of the first runtime.
await Runtime.prefetch({ tools: [javascript({ lib: ['web'] })] })

await using runtime = await Runtime.create({ tools: [javascript({ lib: ['web'] })] })
const result = await runtime.js.exec('text(new URL("/docs", "https://zembed.sh").href)')
console.log(result.output) // [{ type: 'text', text: 'https://zembed.sh/docs' }]
```

The Intl module formats English, and `javascript({ locales })` supplies other locales from the package's `zembed/intl/<tag>.zint` files ([Intl](https://zembed.sh/docs/intl#locales)).

## Tools

| Tool | Purpose | Status |
| :--- | :--- | :---: |
| [JavaScript](#javascript) | Run code and call other tools | ✅ |
| [Filesystem](#filesystem) | Access and use files in a virtual filesystem | ✅ |
| [Custom tools](#custom-tools) | Expose application actions | 🔌 |
| [Search](#search) | Let scripts find custom actions by words | 🔌 |
| [Network](#network) | Let scripts fetch from granted hosts | 🔌 |
| [Shell](#shell) | Run commands in a virtual shell | 🔌 |
| [Python](#python) | Run Python on the private files | 🔌 |

✅ Included by default · 🔌 Register in the application

### JavaScript

Each `runtime.js.exec` call runs JavaScript or erasable TypeScript with fresh globals.

```ts
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// Only the total crosses back to the host.
const result = await runtime.js.exec('const price: number = 21; text(price * 2)')
console.log(result.output)
```

Guides: [libraries](https://zembed.sh/docs/libraries) · [images](https://zembed.sh/docs/images) · [sessions](https://zembed.sh/docs/sessions) · [inputs](https://zembed.sh/docs/inputs) · [manual cells](https://zembed.sh/docs/manual) · [snapshots](https://zembed.sh/docs/snapshots) · [recovery](https://zembed.sh/docs/recovery) · [calling tools from code](https://zembed.sh/docs/guest-tools) · [compared to alternatives](COMPARISON.md#javascript)

### Filesystem

The runtime holds a virtual filesystem that the application and its scripts share, starting in `/work`. Scripts use it through `tools.fs`, and the application reads and edits it without starting an interpreter.

```ts
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// Relative paths start in /work.
await runtime.fs.writeText('price.txt', '21')
const { file } = await runtime.fs.readText('price.txt')

// Reject the edit if the file changed since the read.
await runtime.fs.edit(file, { oldText: '21', newText: '24' })
console.log(await runtime.fs.readFile('price.txt', 'utf8'))
```

Guides: [files](https://zembed.sh/docs/files) · [edits](https://zembed.sh/docs/edits) · [Node `fs`](https://zembed.sh/docs/node-fs) · [backends](https://zembed.sh/docs/backends) · [compared to alternatives](COMPARISON.md#filesystem)

### Custom tools

Register an application action once and call it from both the host and the script.

```ts
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// The host calls the action directly.
console.log(await runtime.market.price())

// The script calls the same action to calculate a total.
const result = await runtime.js.exec('text(2 * await tools.market.price())')
console.log(result.output)
```

Guides: [custom tools and declarations](https://zembed.sh/docs/custom-tools) · [install tools](https://zembed.sh/docs/install-tools)

### Search

A script finds custom actions by words, so a model needs only a few tools declared. Ranking follows [OpenCode's Code Mode](https://github.com/anomalyco/opencode): field-weighted BM25 over each action's name, tool, description and parameter names.

```ts
import { Runtime } from 'zembed'
import { search, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'slack', actions: { post_message: () => 'sent' } }), search()],
})

// The script finds the action by words, then calls it by its path.
const result = await runtime.js.exec(`
  const { items } = await search('post message')
  text(items[0].path + ' ' + await tools.slack.post_message())
`)
console.log(result.output) // [{ type: 'text', text: 'tools.slack.post_message sent' }]
```

Guides: [let scripts find the tools](https://zembed.sh/docs/custom-tools)

### Network

Guest `fetch` reaches the hosts in `permissions.net` only through a transport the application registers. The runtime checks each hop, including every redirect, before the transport sees it.

```ts
import { Runtime } from 'zembed'
import { javascript, network } from 'zembed/tools'

await using runtime = await Runtime.create({
  permissions: { net: ['api.example.org'] },
  // Pass fetch, or any function from a Request to a Response.
  tools: [javascript({ lib: ['web'] }), network({ transport: fetch })],
})

const result = await runtime.js.exec(
  `text(await (await fetch('https://api.example.org/price')).text())`,
)
console.log(result.output)
```

With a store, a named run saves each reply. A new owner fences the old one and settles a lost reply with `runtime.net.reconcile`.

Guides: [network](https://zembed.sh/docs/network)

### Shell

Scripts run on the private files as `sh -c` runs them in bash 5.3, with the shell's own utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. No command reaches a host program, and an unknown one fails with status 127.

```ts
import { Runtime } from 'zembed'
import { sh } from 'zembed/tools'

await using runtime = await Runtime.create({ tools: [sh()] })

// Sort the numbers from smallest to largest.
const result = await runtime.sh.exec('printf "%s\\n" 21 7 14 | sort -n')
console.log(result.stdout) // '7\n14\n21\n'
```

Guides: [shell](https://zembed.sh/docs/shell)

### Python

Sources run on the private files as `python -c` runs them in CPython 3.14, with Zembed's own interpreter. `open` and `os` reach only the view's files, and guests run Python through `tools.py.exec`.

```ts
import { Runtime } from 'zembed'
import { python } from 'zembed/tools'

await using runtime = await Runtime.create({ tools: [python()] })

// Sum the squares from 1 to 10.
const result = await runtime.py.exec('print(sum(n * n for n in range(1, 11)))')
console.log(result.stdout) // '385\n'
```

Guides: [Python](https://zembed.sh/docs/python)

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
