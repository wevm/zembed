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
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#tools">Tools</a> · <a href="https://zembed.sh">Docs</a> · <a href="COMPARISON.md">Comparison</a>
</p>

## Overview

Zembed is a sandbox that an agent harness embeds in its own process. The harness creates a sandbox and decides what code inside it can reach.

| A sandbox holds | What it decides |
| :--- | :--- |
| [Tools](#tools) | What code can call: JavaScript, files, network and the application's own actions |
| [Files](#filesystem) | A virtual filesystem that the application and its scripts share |
| [Permissions](https://zembed.sh/docs/permissions) | Which paths, variables and hosts the tools reach |
| [Limits](https://zembed.sh/docs/limits) | How much work and memory one run may use |

Code runs in a sandbox in two ways. `exec` runs a script to the end. `spawn` lets the harness drive the script and answer the calls the sandbox cannot. [Exec and spawn](https://zembed.sh/docs/exec-spawn) shows both on one script.

| | `exec` | `spawn` |
| :--- | :--- | :--- |
| Who drives the run | The sandbox, to the end | The harness, with `for await` |
| A tool the sandbox supplies | Runs | Runs inside the loop |
| A tool the sandbox lacks | Fails the run with `denied` | Returns to the harness as a pending call |
| Snapshot and replay | No | Yes |

For example, the [JavaScript tool](#javascript) enables **Code Mode**. The agent writes one script that calls several tools, and only the result returns to the model.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to let an agent run code in my app.
```

## Usage

Create a sandbox and run JavaScript. Each `exec` example returns the answer 42.

### TypeScript

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
// The script's last expression is its value.
const result = await sandbox.js.exec('6 * 7')
if (result.status !== 'ok') throw new Error(`The cell ended ${result.status}.`)
console.log(result.value) // 42
```

### Zig

```zig
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{});
    defer sandbox.deinit();

    // The script's last expression is its value, as JSON text.
    var result = try sandbox.js.exec("6 * 7", .{});
    defer result.deinit();
    std.debug.print("{s}\n", .{result.value.?});
}
```

### Rust

```rust
use zembed::Sandbox;

let sandbox = Sandbox::new()?;

// The script's last expression is its value.
let result = sandbox.js.exec("6 * 7").await?;
println!("{:?}", result.value); // Some(Number(42))
```

### Swift

```swift
import Zembed

let sandbox = try await Sandbox.create()

// The script's last expression is its value.
let result = try await sandbox.js.exec("6 * 7")
print(result.value!) // 42
```

### Let the harness answer calls

`spawn` returns a cell. The loop runs the tools the sandbox supplies and yields only the calls the harness owns. A [snapshot](https://zembed.sh/docs/snapshots) taken in the loop body never holds half-done work.

```ts
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'weather', actions: { today: () => 'sunny' } })],
})

// The sandbox runs `weather`. Only `approve` reaches the harness.
const cell = sandbox.js.spawn(`
  const ok = await tools.approve({ sky: await tools.weather.today() })
  text(ok ? 'picnic is on' : 'stay in')`)
for await (const state of cell)
  for (const call of state.pending) cell.resolve({ id: call.id, value: true })
// { output: [{ text: 'picnic is on', type: 'text' }], status: 'ok', stored: {} }
console.log(cell.result)
```

The [manual cells guide](https://zembed.sh/docs/manual) covers deterministic cells, replay from answers and snapshots.

## Installation

The SDKs share one [release](https://github.com/wevm/zembed/releases). The [TypeScript example](bindings/ts/examples/hello.ts) uses `await using` (Node.js 24+). [Zig](examples/hello.zig), [Rust](bindings/rust/examples/sandbox.rs) and [Swift](bindings/swift/Examples/Sandbox/main.swift) require Zig 0.17.1 on `PATH`. Swift needs Xcode 16 on macOS 14 or iOS 17.

```sh
# TypeScript.
npm install zembed

# Zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed

# Swift: add this dependency to Package.swift, then depend on the "Zembed" product.
# .package(url: "https://github.com/wevm/zembed", from: "0.25.12")
```

The TypeScript package loads the WebAssembly module of the sandbox core on demand, one per library, Intl choice and shell. Each module compiles once per process, and `Sandbox.prefetch` compiles one before the first sandbox needs it.

```ts
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// The module loads once, ahead of the first sandbox.
await Sandbox.prefetch({ tools: [javascript({ lib: ['web'] })] })

await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'] })] })
const result = await sandbox.js.exec('text(new URL("/docs", "https://zembed.sh").href)')
console.log(result.output) // [{ type: 'text', text: 'https://zembed.sh/docs' }]
```

## Tools

| Tool | Purpose | Status |
| :--- | :--- | :---: |
| [JavaScript](#javascript) | Run code and call other tools | ✅ |
| [Filesystem](#filesystem) | Access and use files in a virtual filesystem | ✅ |
| [Custom tools](#custom-tools) | Expose application actions | 🔌 |
| [Network](#network) | Let scripts fetch from granted hosts | 🔌 |
| [Shell](#shell) | Run commands in a virtual shell | 🔌 |
| [Python](#python) | Run Python on the private files | 🔌 |

✅ Included by default · 🔌 Register in the application

### JavaScript

Each `sandbox.js.exec` call runs JavaScript or erasable TypeScript with fresh globals.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// Only the total crosses back to the host.
const result = await sandbox.js.exec('const price: number = 21; text(price * 2)')
console.log(result.output)
```

Guides: [libraries](https://zembed.sh/docs/libraries) · [images](https://zembed.sh/docs/images) · [sessions](https://zembed.sh/docs/sessions) · [inputs](https://zembed.sh/docs/inputs) · [manual cells](https://zembed.sh/docs/manual) · [snapshots](https://zembed.sh/docs/snapshots) · [calling tools from code](https://zembed.sh/docs/guest-tools) · [compared to alternatives](COMPARISON.md#javascript)

### Filesystem

The sandbox holds a virtual filesystem that the application and its scripts share, starting in `/work`. Scripts use it through `tools.fs`, and the application reads and edits it without starting an interpreter.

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

Files keep modes, times, owners and links, so `stat`, `ls -l` and `test -x` agree in every SDK, script and shell.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({ files: { '/work/run.sh': 'echo hi' } })

// Mark a script executable and point a link at it.
await sandbox.fs.chmod('run.sh', 0o755)
await sandbox.fs.symlink('run.sh', 'latest')
console.log((await sandbox.fs.stat('latest')).mode.toString(8)) // 100755
```

A live mount leaves a path to one outside worker, which owns its files, revisions and journal. Guest calls never reach it. The host claims it, and a retry with the same ID returns the saved reply.

```ts
import { Sandbox } from 'zembed'
import { live } from 'zembed/backends'
import { fs } from 'zembed/tools'

const saved = new Map<string, { bytes: Uint8Array; revision: number }>()
const binding = { incarnation: '1', provider: 'local', tenant: 'team', workspace: 'notes' }
await using sandbox = await Sandbox.create({
  tools: [
    fs({
      mounts: {
        '/notes': live({
          binding,
          maxBytes: 1024,
          worker: {
            binding: () => binding,
            claim: () => 1,
            // Save each reply under its ID, so a retry never appends twice.
            execute: (_, request) => {
              const reply = saved.get(request.id) ?? { bytes: request.bytes, revision: 2 }
              saved.set(request.id, reply)
              return reply
            },
          },
        }),
      },
    }),
  ],
})

const session = await sandbox.fs.claim('/notes')
const note = {
  bytes: new TextEncoder().encode('done'),
  id: 'note-1',
  op: 'append',
  path: '/notes/log',
} as const
await session.execute(note)
console.log((await session.execute(note)).revision) // 2
```

Guides: [files](https://zembed.sh/docs/files) · [edits](https://zembed.sh/docs/edits) · [Node `fs`](https://zembed.sh/docs/node-fs) · [backends](https://zembed.sh/docs/backends) · [compared to alternatives](COMPARISON.md#filesystem)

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

Guides: [custom tools](https://zembed.sh/docs/custom-tools) · [install tools](https://zembed.sh/docs/install-tools)

### Tool declarations

`declarations()` returns one TypeScript declaration of the tools a sandbox grants, built-ins included. Show it to a model, or check host code against it. Cells erase types and never check them.

```ts
import { Sandbox } from 'zembed/lite'
import { tool } from 'zembed/tools'
import { z } from 'zod'

await using sandbox = await Sandbox.create({
  tools: [
    tool({
      actions: {
        quote: {
          description: 'Returns the price of `units` units in cents.',
          input: z.object({ units: z.number().int() }),
          run: (input) => input.units * 21,
        },
      },
      name: 'market',
    }),
  ],
})

// Each action's schema becomes its input type, and its description a doc comment.
process.stdout.write(await sandbox.declarations())
```

```zig
const std = @import("std");
const sdk = @import("sdk");

const Market = struct {
    fn quote(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "42" };
    }
};

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.tool(.{ .name = "market", .actions = &.{.{
            .name = "quote",
            .description = "Returns the price of `units` units in cents.",
            .schema =
            \\{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}
            ,
            .run = Market.quote,
        }} })},
    });
    defer sandbox.deinit();

    // Each action's schema becomes its input type, and its description a doc comment.
    const declarations = try sandbox.declarations(init.gpa);
    defer init.gpa.free(declarations);
    std.debug.print("{s}", .{declarations});
}
```

Both print the same declaration from the renderer every SDK shares:

```text
declare const tools: {
  market: {
    /** Returns the price of `units` units in cents. */
    quote(input: { units: number; }): Promise<unknown>;
  };
};
```

Guides: [custom tools](https://zembed.sh/docs/custom-tools)

### Network

Guest `fetch` reaches the hosts in `permissions.net` only through a transport the application registers. The sandbox checks each hop, including every redirect, before the transport sees it.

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

With a store, a named run saves each reply. A new owner fences the old one and settles a lost reply with `sandbox.net.reconcile`.

Guides: [network](https://zembed.sh/docs/network)

### Shell

Scripts run on the private files as `sh -c` runs them in bash 5.3, with the shell's own utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. No command reaches a host program, and an unknown one fails with status 127.

```ts
import { Sandbox } from 'zembed'
import { sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [sh()] })

// Sort the numbers from smallest to largest.
const result = await sandbox.sh.exec('printf "%s\\n" 21 7 14 | sort -n')
console.log(result.stdout) // '7\n14\n21\n'
```

Guides: [shell](https://zembed.sh/docs/shell)

### Python

Sources run on the private files as `python -c` runs them in CPython 3.14, with Zembed's own interpreter. `open` and `os` reach only the view's files, and guests run Python through `tools.py.exec`.

```ts
import { Sandbox } from 'zembed'
import { python } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [python()] })

// Sum the squares from 1 to 10.
const result = await sandbox.py.exec('print(sum(n * n for n in range(1, 11)))')
console.log(result.stdout) // '385\n'
```

Guides: [Python](https://zembed.sh/docs/python)

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
