<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/zembed-white.svg">
    <img alt="zembed" src=".github/assets/zembed.svg" width="240">
  </picture>
</h1>

<p align="center">One embeddable runtime for agents, with JavaScript, a shell, Python,<br>files, network and your app's own tools.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zembed/uphill/main/badges/score.svg"></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#tools">Tools</a> · <a href="https://zembed.sh">Docs</a> · <a href="COMPARISON.md">Comparison</a>
</p>

## Overview

An agent harness embeds Zembed in its own process and runs the agent's scripts there.

```mermaid
flowchart LR
  harness["Harness"]
  subgraph runtime["Runtime"]
    scripts["Scripts"] --> files["Files · /work"]
    scripts --> net["Network"]
    scripts --> tools["Tools"]
  end
  harness --> scripts
  tools -.->|"commands"| hand["Hand"]
```

Every language reaches the same files, network and application tools in its own way.

| | Read a file | Call a tool | Fetch a page |
| :--- | :--- | :--- | :--- |
| JavaScript | `tools.fs.readFile('a.txt')` | `tools.market.price('tea')` | `fetch(url)` |
| Python | `open('a.txt').read()` | `tools.market.price('tea')` | `urllib.request.urlopen(url)` |
| Shell | `cat a.txt` | `market.price tea` | `curl $url` |

- **One script, whole task.** A JavaScript script can also run shell and Python scripts and return one result. This is **Code Mode**.
- **Commands on a hand.** A [hand](https://zembed.sh/docs/hands) is a machine that runs commands for the agent. A tool can send it any command, from any language. With [`spawn`](https://zembed.sh/docs/exec-spawn), the harness can also run commands there that a script writes as usual.
- **Permissions and limits.** The application sets which files, variables and hosts scripts [reach](https://zembed.sh/docs/permissions), and how much [work and memory](https://zembed.sh/docs/limits) a run uses.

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
npm install zembed@0.43.0

# Zig.
zig fetch --save git+https://github.com/wevm/zembed.git#v0.43.0

# Rust.
cargo add --git https://github.com/wevm/zembed --tag v0.43.0 zembed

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
| [JavaScript](#javascript) | Run JavaScript and TypeScript | ✅ |
| [Filesystem](#filesystem) | Access and use files in a virtual filesystem | ✅ |
| [Custom tools](#custom-tools) | Expose application actions | 🔌 |
| [Search](#search) | Let scripts find custom actions by words | 🔌 |
| [Network](#network) | Fetch from granted hosts | 🔌 |
| [Shell](#shell) | Run bash scripts and utilities | 🔌 |
| [Python](#python) | Run Python scripts | 🔌 |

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

The runtime holds a virtual filesystem that the application and its scripts share, starting in `/work`. JavaScript uses it through `tools.fs`, Python through `open` and the shell through its commands. The application reads and edits it without starting an interpreter.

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

Register an application action once and call it from the host and from every language.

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

Python calls `tools.market.price()`, and the shell runs `market.price`. The [example](bindings/ts/examples/tools.ts) uses all three.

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

JavaScript's `fetch`, the shell's `curl` and Python's `urllib.request` reach the hosts in `permissions.net` through one transport the application registers. The runtime checks each hop, including every redirect, before the transport sees it.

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

Scripts run on the private files as `sh -c` runs them in bash 5.3, with the shell's own utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. A command the runtime lacks fails with status 127 under `exec`, and `spawn` lets the harness run it on a [hand](https://zembed.sh/docs/hands).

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

Sources run on the private files as `python -c` runs them in CPython 3.14, with Zembed's own interpreter. JavaScript runs Python through `tools.py.exec`, and the shell runs `python3`.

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
