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
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#programs">Programs</a> · <a href="#comparison">Comparison</a>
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
import { Os as Lite } from 'zembed/lite'
import { javascript } from 'zembed/programs'

await using os = await Os.create()

const result = await os.js.exec({ source: 'text(6 * 7)' })

console.log(result.output)

await using selected = await Lite.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})

const total = await selected.js.exec({ source: 'text(2 * await tools.price())' })

console.log(total.output)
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
| [Network](#network) | `network` | HTTPS jobs for subsets of `curl`, `wget` and `git`. | ✅ |
| [Filesystem](#filesystem) | `fs` | A private filesystem with byte ranges, versioned text edits and optional storage. | ✅ |

### JavaScript

In [Code Mode](#usage), JavaScript calls the tools the harness registers. Each `os.js.exec` starts a fresh [cell](specs/javascript/018-cells/). [`os.js.session.create()`](bindings/ts/examples/basic.ts) keeps variables across turns, while `os.js.spawn` and `os.js.restore` let the harness drive a cell manually.

```ts
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  limits: { fuel: 10_000_000 },
  programs: [javascript({ tools: { greet: (name) => `Hello, ${name}!` }, typescript: true })],
})

const result = await os.js.exec({ source: `text(await tools.greet('Ada'))` })

console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]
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

[Zembed’s shell](specs/shell/000-overview/) inspects the whole script before it runs a command. The [TypeScript](bindings/ts/examples/shell.ts) and [Zig](examples/shell.zig) examples share private files with the shell without starting host executables.

With `fs()` and a [live mount](specs/core/008-mounts/), `printf A >> /w/log; cat /w/log` uses one worker claim. The [TypeScript](bindings/ts/examples/live.ts), [Zig](examples/mounts.zig) and [Rust](bindings/rust/examples/live.rs) examples grant read and write separately from `sh()`.

`ls /w` needs `read` and `list`. It returns sorted visible names within the mount limit and 64 KiB.
`rm -f /w/log` needs `read`, `write` and `remove`. The worker checks the observed revision before removal.

For [stored shell lists](specs/shell/009-recovery/), call `view.sh.advance({ job, source, store })` until it returns a result. The [TypeScript](bindings/ts/examples/shell-checkpoint.ts), [Zig](examples/mounts.zig) and [Rust](bindings/rust/examples/shell_transfer.rs) examples use a checkpoint store and the worker's exact journal.

```ts
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [fs(), sh()] })

const source = 'printf A >> log; cat log'
const inspection = await os.sh.inspect({ source })

if (inspection.supported) {
  const result = await os.sh.exec({ source })
  console.log(result.exitCode, new TextDecoder().decode(result.stdout))
} else {
  console.log(inspection.reasons)
}
```

Register `sh()` and `python()` together to run standalone `python` or `python3` commands
in a shell list. Keep `sh` and `py` in the scope. The shell uses the embedded
[Python interpreter](#python) without a host fallback.

```ts
// Run the second command only if the first succeeds.
import { Os } from 'zembed/lite'
import { python, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [sh(), python()] })

const view = os.scope({ programs: ['sh', 'py'] })
const result = await view.sh.exec({ source: `python -c 'print(6)' && python3 -c 'print(7)'` })

console.log(new TextDecoder().decode(result.stdout).trim())
```

Without `python()`, the shell reports both names as unsupported. If the scope excludes
`py`, the shell denies the script before any command runs. Python commands support
neither pipelines nor redirection and cannot resume after interruption.

With `fs` and a mount, shell Python shares the list's `/w` claim. Direct Python calls
retain private files only. The [Zig](examples/mounts.zig), [Rust](bindings/rust/examples/mounts.rs)
and [TypeScript](bindings/ts/examples/mount.ts) examples run `python -c "open('/w/log','w').write('ab')"`
and check a concurrent create.

### Python

`py.exec` runs source and `py.command` accepts `python` or `python3` arguments without a host interpreter. Each call starts with fresh globals. Private files persist across calls, but the host cannot restore an interrupted Python call after process loss.

Each call can opt into [selected operations](specs/python/010-library/README.md) from NumPy, pandas and Matplotlib. These include vector dot products, grouped sums and SVG line plots, not the full packages.

The [TypeScript](bindings/ts/examples/python.ts), [Zig](examples/python.zig) and [Rust](bindings/rust/examples/python.rs) examples filter blank lines with list comprehensions. The interpreter also accepts dictionary comprehensions with string keys. Each loop target must be a single name.

```ts
import { Os } from 'zembed/lite'
import { fs, python } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price': '21' },
  programs: [fs(), python()],
})

const view = os.scope({ permissions: { read: ['/work/price'] } })

const result = await view.py.exec({
  source: `import sys

price = int(open('price').readline())
print(sum([price * int(q) for q in sys.stdin if q.strip()]))`,
  stdin: '1\n\n1\n',
})

console.log(result.stdout.trim())

const echo = await os.py.command({ argv: ['python3', '-c', 'print(input())'], stdin: 'hello\n' })
console.log(echo.stdout.trim())
```

### Commands

`command()` registers a trusted host handler. The [job](specs/core/006-jobs/README.md) passes literal arguments and never searches the host’s `PATH`. The handler must enforce its own policy for host effects.

The [TypeScript](bindings/ts/examples/jobs.ts), [Zig](examples/jobs.zig) and [Rust](bindings/rust/examples/jobs.rs) examples separate binary output, diagnostics and exit status.

With `sh()`, direct `ls`, `mv` and `rm -f` jobs use the [private volume](site/src/content/utilities.md).
A rename needs source read access and write access to both paths. A listing needs directory read access.

`sh()` also registers `yes`, `xargs`, `sleep`, `timeout` and `gtimeout` as direct commands.
Positive sleeps and both timeout wrappers require `permissions.clock`. The [jobs guide](site/src/content/jobs.md) covers timer limits and child grants.

```ts
import { Os } from 'zembed/lite'
import { command } from 'zembed/programs'

const report = command({
  name: 'report',
  run(ctx) {
    if (ctx.args[0] !== 'a | b') return { type: 'fail' }
    if (ctx.initial) return { bytes: Uint8Array.of(255, 0, 65), type: 'stdout' }
    if (ctx.count === 3) return { bytes: new TextEncoder().encode('note'), type: 'stderr' }
    return { code: 7, type: 'exit' }
  },
})

await using os = await Os.create({ programs: [report] })
const view = os.scope({ limits: { fuel: 3 }, programs: ['report'] })

const job = view.command.spawn({ args: ['a | b'], name: 'report' })
const result = await job.wait()
if (result.status !== 'exited') throw new Error(result.status)

const note = new TextDecoder().decode(result.stderr)
console.log(`${result.stdout.length} bytes, stderr: ${note}, exit: ${result.code}`)
```

### Network

Network jobs require a live transport, an exact host grant and a host journal for each request and redirect. The [TypeScript](bindings/ts/examples/network.ts), [Zig](examples/network.zig) and [Rust](bindings/rust/examples/network.rs) examples bind `local.test` without contacting a public service.

```zig
    var os = try sdk.Os.createLite(init.gpa, init.io, .{
        .net = host,
        .programs = &.{sdk.network("curl")},
        .permissions = .{ .net = &.{"local.test"} },
    });
    defer os.deinit();
    const request: sdk.Os.Command.Request = .{
        .name = "curl",
        .network_id = "cancel",
        .args = &.{"https://local.test/hold"},
    };
    const job = try os.command.spawn(request);
    defer job.deinit();
```

### Durable jobs

`Os.createStored` supports `cat` on finite stdin and `pipe` with two `cat` stages. This example suspends after `A` and restores the pipe to return `AB`.

```zig
    var os = try sdk.Os.createStored(init.gpa, init.io, .{
        .store = store,
        .grants = 3,
    });
    defer os.deinit();
    try os.spawn(.{ .id = "copy", .name = "pipe", .stdin = "AB" });
    for (0..5) |_| try os.step();
    var output: [2]u8 = undefined;
    const job = try os.getJob(.{ .id = "copy", .buffer = &output });
    try expect(job.status == .running);
    try expect(job.fuel == 5);
    try equal("A", job.stdout);
    try os.@"suspend"();
```

`Os.restoreStored` resumes one [stored job](specs/core/009-recovery/README.md) from a checkpoint. The store supplies bytes, not grants. Grant `4` permits scalar Python and `8` permits a restricted shell pipeline. Neither permits host access.

```ts
// Release after one poll and pass only the store to the next owner.
import { Os, Recovery } from 'zembed'

const store = Recovery.memory()
const os = await Os.createStored({ grants: 8, store })

const source = new TextEncoder().encode('printf hi | cat')
await os.spawnScript({ id: 'copy', name: 'sh', source })
await os.step()
await os.suspend()

const next = await Os.restoreStored({ grants: 8, store })
const job = await next.wait('copy')
if (job.status !== 'exited') throw new Error(job.status)

console.log(new TextDecoder().decode(job.stdout)) // hi
```

The [TypeScript](bindings/ts/examples/recovery.ts), [Zig](examples/recovery.zig) and [Rust](bindings/rust/examples/recovery.rs) examples exchange the same checkpoint.

Grant `16` records one JavaScript call or a batch of two to eight calls without granting tool access. The host checks the snapshot and requests before `acceptEffect` or `acceptBatch`. Deliver a complete batch in receipt order. Never resend an accepted call.

Grant `20` combines Python and the effect journal. [`spawnPythonFiles`](site/src/content/durable-jobs.md#approve-a-python-file-request) pauses at each file request for host approval. Takeover after acceptance without a recorded reply fails the job. Reconcile the destination before starting another job.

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
const result = await os.fs.edit({ file, newText: '21', oldText: '19' })

console.log(result.status)
```

The [patch example](bindings/ts/examples/patch.ts) finds a price with `grep` and guards `applyPatch` with the file version. A failed hunk leaves all files unchanged. An open handle keeps its bytes across rename and unlink.

Reuse a buffer with `await handle.readInto({ buffer, offset: 0n })`. The count excludes the untouched tail. Omit `offset` to advance the shared cursor. The [Zig](examples/files.zig) and [Rust](bindings/rust/examples/files.rs) examples use the same contract.

### Live mounts

`os.mount()` claims a live `/w` workspace through a worker with its own grants and journal. A new claim fences the previous session. The [TypeScript](bindings/ts/examples/mount.ts), [Zig](examples/mounts.zig) and [Rust](bindings/rust/examples/mounts.rs) examples recover a create receipt after a peer writes.

Use `create` without a revision to publish a whole file only if absent. If a peer creates it first, the worker returns `conflict`. Workers without atomic create support return `unsupported`.

```zig
        var worker = Worker{};
        var os = try sdk.Os.createLite(init.gpa, init.io, .{
            .programs = &.{sdk.fs()},
            .mount = .{ .binding = original, .worker = worker.adapter(), .grants = writer },
        });
        defer os.deinit();
        const first = try os.mount();
```

### Private branches

`fork` copies private files and their access rules, not live mounts or network grants. `diff` freezes the review, and `apply` rejects a parent that changed even if its bytes match again. The [TypeScript](bindings/ts/examples/fork.ts), [Zig](examples/forks.zig) and [Rust](bindings/rust/examples/fork.rs) examples publish the earlier edit.

```ts
// Publish 21 even though the branch now contains 23.
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

await using branch = await os.fork()
await branch.fs.writeFile({ data: '21', mode: 'replace', path: 'price.txt' })
const changes = await branch.diff()

await branch.fs.writeFile({ data: '23', mode: 'replace', path: 'price.txt' })

const result = await os.apply({ changes })
const published = await os.fs.readText({ path: 'price.txt' })

console.log(result.status, published.text) // committed 21
```

### Private file stores

Pass a [store](site/src/content/stores.md) to keep `/work`, edit receipts and [review results](site/src/content/forks.md) across owners. `memory()` lasts for one process. `sqlite(db, { key })` survives a restart with the same local database and key. JavaScript starts fresh.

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

// Reuse the receipt without replacing the later append.
const retry = await next.fs.edit({ file, newText: 'B', oldText: 'A', request })
assert.deepEqual(retry, first)
assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
```

`Os.restore` claims the existing files and stops the old owner from writing. The [TypeScript](bindings/ts/examples/store.ts), [Zig](examples/store.zig) and [Rust](bindings/rust/examples/store.rs) examples repeat the original edit after a later append. The retry returns the saved result and leaves `BC` intact.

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

#### Engine design

| Design | zembed | djs | Ibex | QuickJS-NG |
| :--- | :--- | :--- | :--- | :--- |
| Implementation | Zig | Rust | Rust and C | C |
| Interpreter | [Frame-relative register windows](src/registers.zig) | Stack | [Registers](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/dispatch.c) | Stack |
| Garbage collection | [Mark and compact](src/gc.zig) | Mark and compact | [Generational](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-heap/src/gc.rs) | Reference counting with cycle collection |
| Execution limits | Pause or fail | Return to host | Pause | Throw on interrupt |

Each instruction names its operands through a fixed window in its frame. Native and Wasm use the same windows, including across a pause. The [collector](src/liveness.zig) drops references in locals that no continuation reads.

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
