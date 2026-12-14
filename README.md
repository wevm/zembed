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

<p align="center">
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#programs">Programs</a> · <a href="#comparison">Comparison</a> · <a href="bench/README.md">Benchmarks</a>
</p>

## Overview

Zembed is a lightweight OS for agent harnesses. The harness creates an `Os` in Zig, Rust or TypeScript, chooses its [programs](#programs) and sets permissions and resource limits. The agent writes scripts that use the tools the harness exposes.

For example, the [JavaScript](#javascript) program powers **Code Mode**. The agent writes a script that calls tools the harness provides, combines their results and returns only what the model needs.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to let an agent run code in my app.
```

## Usage

The harness registers a `price` tool. The script calls it and emits the total for two items, `42`.

**[TypeScript](bindings/ts/examples/os.ts)**

```ts
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})

const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
console.log(result.output)
```

**[Zig](examples/hello.zig)**

```zig
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var os = try sdk.Os.create(init.gpa, init.io, .{
        .programs = &.{sdk.javascript(.{ .tools = &.{"price"}, .tool = price })},
    });
    defer os.deinit();

    var result = try os.js.exec(.{ .source = "text(2 * await tools.price())" });
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}

fn price(_: ?*anyopaque, _: std.Io, _: sdk.Call) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "21" };
}
```

**[Rust](bindings/rust/examples/os.rs)**

```rust
use zembed::{Os, json};

let os = Os::with_tool("price", |_, _| async { Ok(json!(21)) })?;
let result = os.js.exec("text(2 * await tools.price())").await?;
```

## Installation

The three SDKs share one [release](https://github.com/wevm/zembed/releases). The [TypeScript examples](bindings/ts/examples/os.ts) use `await using` (Node.js 24+). [Zig](examples/os.zig) and [Rust](bindings/rust/examples/os.rs) require Zig 0.17.1 on `PATH`.

```sh
# TypeScript.
npm install zembed

# Zig. Import the dependency's `sdk` module in build.zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed
```

In Rust, start with `let os = Os::new()?` and call `os.js.exec("text(42)").await?`.
Use [`os.js.new_session()`](bindings/rust/examples/session.rs) to keep bindings across turns.

## Programs

`Os.create()` installs JavaScript and a private filesystem by default. It grants no guest tools or host file access. Each explicit [registration](specs/core/001-kernel/README.md#program-admission) replaces its matching default. Duplicate registrations fail.

To install only the listed programs, use [`zembed/lite`](bindings/ts/examples/files.ts), [Zig `Os.createLite`](examples/files.zig) or [Rust `Os::create_lite`](bindings/rust/examples/files.rs). Lite starts empty. On either entry, `scope({ programs: [] })` disables all programs.

| Program | Register | Description | Status |
| :--- | :--- | :--- | :---: |
| [JavaScript](#javascript) | `javascript` | An embedded JavaScript interpreter with [Code Mode](#usage) and resumable sessions. | ✅ |
| [Shell](#shell) | `sh` | An opt-in shell with pipes, redirection and a subset of Unix utilities. | ✅ |
| [Python](#python) | `python` | An embedded interpreter for a subset of Python and its standard library. | ✅ |
| [Commands](#commands) | `command` | Host functions with command names, arguments, standard streams and exit codes. | ✅ |
| [Network](bindings/ts/examples/network.ts) | `network` | HTTPS requests to hosts the harness allows. | ✅ |
| [Filesystem](#filesystem) | `fs` | A private filesystem with byte ranges, versioned text edits and optional storage. | ✅ |

### JavaScript

In [Code Mode](#usage), JavaScript calls the tools the harness registers. Each `os.js.exec` starts a fresh [cell](specs/javascript/018-cells/). [`os.js.session.create()`](bindings/ts/examples/basic.ts) keeps variables across turns, while `os.js.spawn` and `os.js.restore` let the harness drive a cell manually.

```ts
// Run with the default programs and no host tools.
import { Os } from 'zembed'

await using os = await Os.create()
const result = await os.js.exec({ source: 'text(6 * 7)' })
console.log(result.output)
```

Within [one cell](examples/os.zig), views of a `SharedArrayBuffer` share bytes.
`Atomics.waitAsync` can wake on a later job. Cells do not share memory with each other.
The Web and Node images also run [WebAssembly modules](src/lib/README.md) as guest JavaScript.
The optional [Intl and Temporal image](src/lib/intl/README.md) adds locale data, calendars and time zones.

#### Session events

Register listeners once for all `session.exec` turns. The [TypeScript](bindings/ts/examples/basic.ts), [Zig](examples/sdk.zig) and [Rust](bindings/rust/examples/events.rs) drivers notify listeners in registration order before tools run. Only tool handlers supply answers.

In TypeScript, `on` and `addEventListener` return an unsubscribe function. Alternatively, pass the same event name and function to `off` or `removeEventListener`.

```ts
// Observe two turns, then detach.
import { Os } from 'zembed'

await using os = await Os.create()
const session = os.js.session.create()
const unsubscribe = session.on('text', (event) => console.log(event.text))
try {
  await session.exec({ source: 'store("n", 41)' })
  await session.exec({ source: 'text(load("n") + 1)' })
} finally {
  unsubscribe()
  session.close()
}
```

### Shell

[Zembed’s shell](bindings/ts/examples/shell.ts) runs scripts and utilities such as `cat`, `grep` and `sort` without host executables.

```ts
import { Os } from 'zembed'
import { sh } from 'zembed/programs'

await using os = await Os.create({ programs: [sh()] })

const result = await os.sh.exec({ source: 'printf hello > message.txt && cat message.txt' })
console.log(new TextDecoder().decode(result.stdout))
```

### Python

[Zembed’s Python interpreter](bindings/ts/examples/python.ts) runs natively and in WebAssembly without a host Python installation. It shares private files with other programs.

```ts
import { Os } from 'zembed'
import { python } from 'zembed/programs'

await using os = await Os.create({ programs: [python()] })

const result = await os.py.exec({ source: 'print(sum([19, 23]))' })
console.log(result.stdout)
```

### Commands

`command()` registers a host function as a [named command](bindings/ts/examples/jobs.ts). Zembed never searches the host’s `PATH`.

```ts
import { Os } from 'zembed'
import { command } from 'zembed/programs'

await using os = await Os.create({
  programs: [
    command({
      name: 'greet',
      run(call) {
        if (call.initial) return { bytes: new TextEncoder().encode('Hello!'), type: 'stdout' }
        return { code: 0, type: 'exit' }
      },
    }),
  ],
})

const result = await os.command.exec({ name: 'greet' })
console.log(new TextDecoder().decode(result.stdout))
```

### Filesystem

The [filesystem program](specs/core/002-volume/README.md#file-surfaces) exposes a private `/work` to the harness without an interpreter. Views share files until the owner closes. The tree never touches host files or enters JavaScript snapshots.

`readText` returns a file reference that identifies the path, volume version and byte range. If a peer writes anywhere on the volume, `edit` returns `conflict` without writing. The [TypeScript](bindings/ts/examples/files.ts), [Zig](examples/files.zig) and [Rust](bindings/rust/examples/files.rs) examples use this guard.

```ts
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

const { file } = await os.fs.readText({ path: 'price.txt' })
const result = await os.fs.edit({ file, oldText: '19', newText: '21' })
console.log(result.status)
```

#### Private file stores

Pass a [store](site/src/content/stores.md) to keep `/work` and edit receipts across owners. `memory()` lasts for one process. `sqlite(db, { key })` survives a restart with the same local database and key. JavaScript starts fresh.

```ts
import * as assert from 'node:assert/strict'
import { Os } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using os = await Os.create({ files: { '/work/log': 'A' }, store })
const { file } = await os.fs.readText({ path: 'log' })
const request = { sequence: 1, stream: 'review' }
const first = await os.fs.edit({ file, newText: 'B', oldText: 'A', request })

await using next = await Os.restore({ store })
await next.fs.appendFile({ data: 'C', path: 'log' })
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
```

`Os.restore` claims the existing files and stops the old owner from writing. The [TypeScript](bindings/ts/examples/store.ts), [Zig](examples/store.zig) and [Rust](bindings/rust/examples/store.rs) examples repeat the original edit after a later append. The retry returns the saved result and leaves `BC` intact.

## Comparison

For speed and memory comparisons by program, see [Benchmarks](bench/README.md).

### JavaScript engine

#### Execution and persistence

| Capability | [zembed](src/snapshot.zig) | [djs](https://github.com/earendil-works/djs/blob/21eda41a/ARCH.md) | [Ibex](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/snapshot.rs) | [QuickJS-NG](https://github.com/quickjs-ng/quickjs/blob/a71d444b/quickjs.h) |
| :--- | :---: | :---: | :---: | :---: |
| Durable mid-loop snapshots | ✅ | ❌ | ❌ | ❌ |
| Mid-loop serialization | ✅ | ✅¹ | ❌ | ❌ |
| In-memory preemption | ✅ | ✅ | ✅ | ❌ |
| Fuel budgets | ✅ | ✅ | ✅ | ❌ |
| Realm snapshots | ✅ | ✅ | ✅ | ❌ |
| Object graph serialization | ✅ | ✅ | ✅ | ✅ |

¹ djs can restore a [same-build memory image](https://github.com/earendil-works/djs/blob/21eda41a/crates/djs-core/src/vm/mod.rs) mid-loop. Its durable snapshots require an idle point. zembed resumes mid-loop without recompiling the script on compatible hosts.

#### Engine design

| Design | zembed | djs | Ibex | QuickJS-NG |
| :--- | :--- | :--- | :--- | :--- |
| Implementation | Zig | Rust | Rust and C | C |
| Interpreter | [Frame-relative register windows](src/registers.zig) | Stack | [Registers](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/dispatch.c) | Stack |
| Garbage collection | [Mark and compact](src/gc.zig) | Mark and compact | [Generational](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-heap/src/gc.rs) | Reference counting with cycle collection |
| Execution limits | Pause or fail | Return to host | Pause | Throw on interrupt |

Each instruction names its operands through a fixed window in its frame. Native and Wasm use the same windows, including across a pause. The [collector](src/liveness.zig) drops references in locals that no continuation reads.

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
