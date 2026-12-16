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

// The script sends its answer to the host through text().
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

    // The script sends its answer to the host through text().
    var result = try sandbox.js.exec("text(6 * 7)", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}
```

### Rust

```rust
use zembed::Sandbox;

let sandbox = Sandbox::new()?;

// The script sends its answer to the host through text().
let result = sandbox.js.exec("text(6 * 7)").await?;
println!("{:?}", result.output);
```

## Installation

The three SDKs share one [release](https://github.com/wevm/zembed/releases). The [TypeScript example](bindings/ts/examples/hello.ts) uses `await using` (Node.js 24+). [Zig](examples/hello.zig) and [Rust](bindings/rust/examples/sandbox.rs) require Zig 0.17.1 on `PATH`.

```sh
# TypeScript.
npm install zembed@0.21.1

# Zig.
zig fetch --save git+https://github.com/wevm/zembed.git#v0.21.1

# Rust.
cargo add --git https://github.com/wevm/zembed --tag v0.21.1 zembed
```

## Tools

| Tool | Purpose | Status |
| :--- | :--- | :---: |
| [JavaScript](#javascript) | Run code and call other tools | ✅ |
| [Filesystem](#filesystem) | Access and use files in a virtual filesystem | ✅ |
| [Custom tools](#custom-tools) | Expose application actions | 🔌 |
| [Network](#network) | Let scripts fetch from granted hosts | 🔌 |
| [Shell](#shell) | Run commands in a virtual shell | 🚧 |
| [Python](#python) | Run code | 🚧 |

✅ Included by default · 🔌 Register in the application · 🚧 Planned

### JavaScript

Each `sandbox.js.exec` call runs JavaScript or erasable TypeScript with fresh globals.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// Only the total crosses back to the host.
const result = await sandbox.js.exec('const price: number = 21; text(price * 2)')
console.log(result.output)
```

`lib` takes tsconfig names. `web` and `node` add host APIs. `esnext.intl` and `esnext.temporal` load the Intl and Temporal image only for the sandbox that asks.

```ts
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node', 'esnext.intl'] })],
})

// Prints 2027-01-01.
const result = await sandbox.js.exec(
  `text(Temporal.PlainDate.from('2026-12-31').add({ days: 1 }).toString())`,
)
console.log(result.output)
```

`Image.build` runs trusted setup scripts once and returns an image. Every cell of a sandbox that registers it starts from that state.

```ts
import { Image, Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// Setup runs once. Each cell starts from its result.
const image = await Image.build({
  scripts: [`globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)`],
})
await using sandbox = await Sandbox.create({ tools: [javascript({ image })] })
const result = await sandbox.js.exec('text(money(4200))')
console.log(result.output)
```

[Compare to alternatives](COMPARISON.md#javascript)

#### Sessions

A session keeps globals across turns. Each turn produces its own output.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()

try {
  // The second turn uses the price from the first turn.
  await session.exec('globalThis.price = 21')
  const result = await session.exec('text(price * 2)')
  console.log(result.output)
} finally {
  session.close()
}
```

#### Pass data to a cell

A cell reads JSON context and single-use bytes from `zembed:cell`, so the host never interpolates values into source. `js.exec`, `js.spawn` and sessions accept both. `cell.emit` sends one-way messages that arrive as events, apart from output.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The source stays fixed. Only the context changes between cells.
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  const data = cell.bytes.take('input')
  cell.emit('progress', { user: cell.context.user, length: data.length })
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { bytes: { input: new Uint8Array([1, 2, 3]) }, context: { items: [1, 2], user: 'Ada' } },
)
// A progress message, then the text.
console.log(cell.state.events)
cell.close()
```

#### Repeat a cell

A deterministic cell draws `Math.random()` and `crypto` from a seed and reads a clock that moves only when an answer passes `now`. The same seed and answers repeat the run, also across a snapshot.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The id and the time come from the seed and the answer, not the machine.
const cell = sandbox.js.spawn(
  'const id = Math.random(); text([await tools.version(), id, Date.now()])',
  { deterministic: { seed: 7, startedAt: Date.UTC(2026, 11, 15) } },
)
const call = cell.state.pending[0]!
// [{ text: '["1.4.0",0.8202466665411988,1797327000000]', type: 'text' }]
console.log(
  cell.resolve({ id: call.id, now: Date.UTC(2026, 11, 15, 9, 30), value: '1.4.0' }).events,
)
cell.close()
```

#### Replay a cell

`takeAnswers()` returns what a deterministic cell's calls settled with. Passing them to `spawn` with the same seed rebuilds the cell where it waited, and a different call fails with `diverged`.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The second cell replays the first cell's answer and waits on `approve` again.
const source = 'const v = await tools.version(); text(await tools.approve(v) ? v : "hold")'
const deterministic = { seed: 7, startedAt: Date.UTC(2026, 11, 15) }
const first = sandbox.js.spawn(source, { deterministic })
first.resolve({ id: 1, value: '1.4.0' })
const cell = sandbox.js.spawn(source, { answers: first.takeAnswers(), deterministic })
// [{ id: 2, input: '1.4.0', name: 'approve', type: 'tool' }]
console.log(cell.state.pending)
first.close()
cell.close()
```

#### Run supplied tools in the loop

`for await` runs the sandbox's own tools and timers and returns only the calls the harness owns. Nothing runs between passes, so a snapshot in the loop body is always clean.

```ts
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'weather', actions: { today: () => 'sunny' } })],
})

// The loop runs `weather`. Only `approve` reaches the harness.
const cell = sandbox.js.spawn(`
  const ok = await tools.approve({ sky: await tools.weather.today() })
  text(ok ? 'picnic is on' : 'stay in')`)
for await (const state of cell)
  for (const call of state.pending) cell.resolve({ id: call.id, value: true })
// { output: [{ text: 'picnic is on', type: 'text' }], status: 'ok', stored: {} }
console.log(cell.result)
```

#### Call sandbox tools from JavaScript

A script reaches the same tools as the host under `tools`, so a tool name never clashes with a global. `tools.js.exec` runs another script, and `tools.fs` accesses the same files. The child starts with fresh globals, inherits the parent’s tools by default and shares its resource limits.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec(`
  // Run a child script that saves a unit price in /work.
  const child = await tools.js.exec('await tools.fs.writeFile("price.txt", "21")')
  if (child.status !== 'ok') throw new Error(child.status)

  // Read the child's file and return only the total for two items.
  const price = await tools.fs.readFile('price.txt', 'utf8')
  text(2 * Number(price))
`)
console.log(result.output)
```

### Filesystem

The sandbox holds a virtual filesystem that the application and its scripts share, starting in `/work`. The application can read and edit files without starting an interpreter.

Scripts use the files through `tools.fs`. The [Node library](site/src/content/node-fs.md) adds `node:fs`, `fs/promises` and `require('fs')` over the same files. Enable it with `javascript({ lib: ['node'] })` in TypeScript, `-Dlib=node` in Zig or the `node` feature in Rust.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// Relative paths start in /work.
await sandbox.fs.writeText('price.txt', '21')
const { file } = await sandbox.fs.readText('price.txt')

// Reject the edit if the file changed since the read.
await sandbox.fs.edit(file, { oldText: '21', newText: '24' })
console.log(await sandbox.fs.readFile('price.txt', 'utf8'))
```

[Compare to alternatives](COMPARISON.md#filesystem)

### Custom tools

Register an application action once and call it from both the host and the script.

```ts
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

// The host calls the action directly.
console.log(await sandbox.market.price())

// The script calls the same action to calculate a total.
const result = await sandbox.js.exec('text(2 * await tools.market.price())')
console.log(result.output)
```

### Network

Guest `fetch` reaches the hosts in `permissions.net` only through a transport the application registers. The sandbox checks each hop, including every redirect, before the transport sees it. With a `store`, `exec(source, { id })` saves each hop, so a rerun returns saved replies and never resends a lost one.

```ts
import { Sandbox } from 'zembed'
import { javascript, network } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  permissions: { net: ['api.example.org'] },
  // Pass fetch, or any function from a Request to a Response.
  tools: [javascript({ lib: ['web'] }), network({ transport: fetch })],
})

const result = await sandbox.js.exec(
  `text(await (await fetch('https://api.example.org/price')).text())`,
)
console.log(result.output)
```

### Shell

**Planned.** The sandbox will run commands in a virtual shell, without host executables.

```ts
// Planned API. The SDK does not yet export sh().
import { Sandbox } from 'zembed'
import { sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [sh()] })

// Sort the numbers from smallest to largest.
const result = await sandbox.sh.exec('printf "%s\\n" 21 7 14 | sort -n')
console.log(result.output)
```

### Python

**Planned.** The sandbox will run Python code, without a host Python installation.

```ts
// Planned API. The SDK does not yet export python().
import { Sandbox } from 'zembed'
import { python } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [python()] })

// Print the sum of three numbers.
const result = await sandbox.py.exec('print(sum([21, 7, 14]))')
console.log(result.output)
```

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
