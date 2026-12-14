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
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#programs">Programs</a> · <a href="#comparison">Comparison</a>
</p>

## Overview

Zembed is an embeddable sandbox for agent code. By default, agents can read and write files in the sandbox’s private `/work` directory without access to host files or the network.

The host application uses the TypeScript, Zig or Rust SDK to choose which [actions](#register-an-action) each task can call and [set resource limits](#scope-a-task-and-set-limits). In **Code Mode**, an agent combines those actions in JavaScript or erasable TypeScript and returns only the result the model needs.

Before upgrading, finish pending cells on the old build. The new guest image rejects old cell snapshots. Follow the [migration guide](site/src/content/migration.md).

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to let an agent run code in my app.
```

## Usage

Run [one script](bindings/ts/examples/hello.ts) in a fresh sandbox. `text` sends `42` back to the harness.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec({ source: 'text(6 * 7)' })
console.log(result.status, result.output)
```

### Register an action

The harness registers a `market.price` action. The script calls it and emits the total for two items, `42`.

**[TypeScript](bindings/ts/examples/os.ts)**

```ts
import { Sandbox } from 'zembed'
import { program } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  programs: [program({ name: 'market', actions: { price: () => 21 } })],
})

console.log(await sandbox.market.price()) // 21
const result = await sandbox.js.exec({
  source: 'const n: number = await sandbox.market.price(); text(2 * n)',
})
console.log(result.output)
```

**[Zig](examples/hello.zig)**

```zig
const std = @import("std");
const sdk = @import("sdk");

pub fn main(init: std.process.Init) !void {
    var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
        .programs = &.{sdk.program(.{
            .name = "market",
            .actions = &.{.{ .name = "price", .run = price }},
        })},
    });
    defer sandbox.deinit();

    var result = try sandbox.js.exec(.{ .source = "text(2 * await sandbox.market.price())" });
    defer result.deinit();
    std.debug.print("{s}\n", .{result.output[0].text});
}

fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
    return .{ .value = "21" };
}
```

**[Rust](bindings/rust/examples/sandbox.rs)**

```sh
# Run the same calculation from the repository root.
cargo run --example sandbox
```

## Installation

The three SDKs share one [release](https://github.com/wevm/zembed/releases). The [TypeScript examples](bindings/ts/examples/os.ts) use `await using` (Node.js 24+). [Zig](examples/hello.zig) and [Rust](bindings/rust/examples/sandbox.rs) require Zig 0.17.1 on `PATH`.

```sh
# TypeScript.
npm install zembed

# Zig. Import the dependency's `sdk` module in build.zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed
```

In Rust, start with `let sandbox = Sandbox::new()?` and call `sandbox.js.exec("text(42)").await?`.
Use [`sandbox.js.new_session()`](bindings/rust/examples/session.rs) to keep bindings across turns.

## Programs

`Sandbox.create()` installs JavaScript and a private filesystem. Explicit registrations add custom programs or replace matching defaults. Duplicate registrations fail.

To install only the listed programs, use [`zembed/lite`](bindings/ts/examples/files.ts), [Zig `Sandbox.createLite`](examples/files.zig) or [Rust `Sandbox::create_lite`](bindings/rust/examples/files.rs). Lite starts empty. On either entry, `scope({ programs: [] })` disables all programs.

| Program | Register | What it does |
| :--- | :--- | :--- |
| [JavaScript](#javascript) | `javascript` | Runs a fresh script or keeps a session across turns. |
| [Filesystem](#filesystem) | `fs` | Shares private files across runs and supports guarded edits. |
| [Custom](#usage) | `program` | Exposes named host actions to scripts and the application. |

### Scope a task and set limits

Keep the owner in the application. Pass a [view](site/src/content/permissions.md) to each task. A view can remove programs, restrict private paths or lower the fuel and memory ceilings.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({ files: { '/work/price': '21' } })
const view = sandbox.scope({
  programs: ['js', 'fs'],
  permissions: { read: ['/work/price'], write: [] },
  limits: { fuel: 100_000, memoryBytes: 8 << 20 },
})
try {
  console.log(view.capabilities)
  const result = await view.js.exec({
    source: `
      const price = await sandbox.fs.readText({ path: 'price' })
      text(2 * Number(price.text))
    `,
  })
  console.log(result.status, result.output)
} finally {
  view.revoke()
}
```

`capabilities` reports `limits`, languages and custom programs. With `fs`, it also reports `cwd` and private file `permissions`. `view.revoke()` expires the view and all its descendants. The owner and sibling views remain usable.

Fuel measures interpreter work, not elapsed time. Use an [abort signal](site/src/content/cancellation.md) for a deadline. The sandbox has 256 concurrent handler slots. A handler runs with host authority and must validate its input.

### JavaScript

Fresh runs accept erasable TypeScript by default. Register `javascript({ typescript: false })` for JavaScript alone. Manual cells and session turns default to JavaScript and take `language: 'ts'` for TypeScript.

In [Code Mode](#usage), JavaScript calls the programs the harness registers. Each `sandbox.js.exec` starts a fresh cell. [`sandbox.js.session.create()`](bindings/ts/examples/basic.ts) keeps variables across turns, while `sandbox.js.spawn` and `sandbox.js.restore` let the harness drive a cell manually.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec({ source: 'text(6 * 7)' })
console.log(result.output)
```

### Save and restore a session

Use a [session](site/src/content/sessions.md) when a later turn needs a variable from an earlier turn. Save a snapshot before closing the session. The restored turn prints `42`.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const session = sandbox.js.session.create()
const snapshot = await (async () => {
  try {
    await session.exec({ source: 'globalThis.count = 41' })
    return session.snapshot()
  } finally {
    session.close()
  }
})()
const resumed = sandbox.js.session.restore({ snapshot })
try {
  console.log((await resumed.exec({ source: 'text(++count)' })).output)
} finally {
  resumed.close()
}
```

### Settle a pending call

Use `spawn` for manual approval. A guest call through `tools` waits for the application instead of dispatching a registered action. Check the pending operation and input before calling `resolve` or `reject` with its ID.

```ts
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const cell = sandbox.js.spawn({ source: 'text(await tools.approve(42))' })
try {
  const call = cell.state.pending[0]
  if (call?.type !== 'tool' || call.name !== 'approve') throw Error('Unexpected call')
  const state = call.input === 42
    ? cell.resolve({ id: call.id, value: true })
    : cell.reject({ id: call.id, message: 'Declined' })
  console.log(state.status, state.events)
} finally {
  cell.close()
}
```

The guest emits `true`. For an external write, [record the outcome](site/src/content/recovery.md) before delivering it. A snapshot alone cannot establish whether a service committed a write.

### Filesystem

The filesystem program exposes a private `/work` to the harness without starting the interpreter. Views share files until the owner closes. The tree never touches host files or enters JavaScript snapshots.

`readText` returns a file reference that identifies the path, volume version and byte range. If a peer writes anywhere on the volume, `edit` returns `conflict` without writing. The [TypeScript](bindings/ts/examples/files.ts), [Zig](examples/files.zig) and [Rust](bindings/rust/examples/files.rs) examples use this guard.

```ts
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

const { file } = await sandbox.fs.readText({ path: 'price.txt' })
const result = await sandbox.fs.edit({ file, oldText: '19', newText: '21' })
console.log(result.status)
```

#### Private file stores

Pass a [store](site/src/content/stores.md) to keep `/work` and edit receipts across owners. `memory()` lasts for one process. `sqlite(db, { key })` survives a restart with the same local database and key. JavaScript starts fresh.

```ts
import * as assert from 'node:assert/strict'
import { Sandbox } from 'zembed'
import { memory } from 'zembed/stores'

const store = memory()
await using sandbox = await Sandbox.create({ files: { '/work/log': 'A' }, store })
const { file } = await sandbox.fs.readText({ path: 'log' })
const request = { sequence: 1, stream: 'review' }
const first = await sandbox.fs.edit({ file, newText: 'B', oldText: 'A', request })

await using next = await Sandbox.restore({ store })
await next.fs.appendFile({ data: 'C', path: 'log' })
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
```

`Sandbox.restore` claims the existing files and stops the old owner from writing. The [TypeScript](bindings/ts/examples/store.ts), [Zig](examples/store.zig) and [Rust](bindings/rust/examples/store.rs) examples repeat the original edit after a later append. The retry returns the saved result and leaves `BC` intact.

## Comparison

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

#### Performance

The tables show medians from 16 runs on one Linux x86-64 core. The last column divides the lowest competing median by zembed’s before rounding.

| Workload | zembed | djs | Ibex | QuickJS | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Cell startup | 0.96 ms | 2.03 ms | 9.83 ms | 1.95 ms | 2.03× |
| Numeric loop | 1.33 ms | 269.22 ms | 79.92 ms | 121.00 ms | 59.87× |
| Function calls | 7.53 ms | 13.35 ms | 14.93 ms | 8.03 ms | 1.07× |
| JSON | 25.97 ms | 50.22 ms | 37.07 ms | 92.24 ms | 1.43× |
| Schema validation | 11.43 ms | 44.69 ms | 17.22 ms | 26.35 ms | 1.51× |
| Generators | 2.29 ms | 43.92 ms | 22.95 ms | 9.71 ms | 4.24× |
| Array pipeline | 10.72 ms | 21.70 ms | 32.28 ms | 16.89 ms | 1.58× |
| Map churn | 19.04 ms | 49.16 ms | 22.59 ms | 19.39 ms | 1.02× |
| 16 MiB buffer | 6.34 ms | 11.10 ms | 15.68 ms | 8.86 ms | 1.40× |
| Empty cell memory | 2.12 MiB | 4.95 MiB | 11.08 MiB | 3.91 MiB | 1.84× |
| Map churn memory | 3.54 MiB | 5.61 MiB | 16.31 MiB | 4.11 MiB | 1.16× |
| 100,000 live objects | 11.43 MiB | 12.71 MiB | 18.33 MiB | 13.77 MiB | 1.11× |

The [snapshot benchmark](bench/cell_snap.zig) keeps 20,000 objects live while a cell waits on a call. A fresh process restores the snapshot, settles the call and finishes the run.

| Operation | zembed | djs | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Snapshot size | 298415 bytes | 603178 bytes | 2.02× |
| Restore and finish | 4.50 ms | 34.92 ms | 7.75× |

These results use `0a8d8d0` plus the strided byte reduction. The [29-script comparison](bench/README.md) uses `780eaa2` and includes buffer rotation, object rotation and log search.

### Filesystem performance

The [benchmarks](bench/README.md#private-filesystem) measure operations by path on a warm in-memory file.
Reads and appends start with an 8 MiB file. Each table shows median times on one Linux x86-64 core.
The last column divides the lowest competing median in each row by zembed’s before rounding.

#### Zig

Zig reuses a caller buffer for reads. Each filesystem ran 36 trials.

| Workload | zembed | LatticeDB MemoryVfs | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Read 64 B | 78 ns | 200 ns | 2.57× |
| Read 64 KiB | 2.836 µs | 3.390 µs | 1.20× |
| Append 64 B | 80 ns | 409 ns | 5.11× |
| Replace 64 KiB file | 1.440 µs | 2.253 µs | 1.57× |
| Replace 8 MiB file | 553 µs | 956 µs | 1.73× |

#### Rust

Rust returns a new vector for each read. Each filesystem ran 42 trials.

| Workload | zembed | Wasmer `virtual-fs` | Zembed vs best |
| :--- | ---: | ---: | ---: |
| Read 64 B | 134 ns | 300 ns | 2.23× |
| Read 64 KiB | 2.858 µs | 2.967 µs | 1.04× |
| Append 64 B | 152 ns | 252 ns | 1.66× |
| Replace 64 KiB file | 1.559 µs | 1.632 µs | 1.05× |
| Replace 8 MiB file | 619 µs | 896 µs | 1.45× |

#### TypeScript (Wasm)

Node.js and Bun each ran seven trials per filesystem and awaited each file replacement.
N/A means the benchmark has no comparable result for that host.

| Workload | zembed | Node VFS | memfs | Zembed vs best |
| :--- | ---: | ---: | ---: | ---: |
| Replace 64 KiB file on Node.js | 3.04 µs | 14.82 µs | 20.18 µs | 4.88× |
| Replace 8 MiB file on Node.js | 686 µs | 2,816 µs | 4,020 µs | 4.10× |
| Replace 64 KiB file on Bun | 5.43 µs | N/A | 18.46 µs | 3.40× |
| Replace 8 MiB file on Bun | 899 µs | N/A | 1,449 µs | 1.61× |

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
