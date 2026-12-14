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

Zembed is an embeddable sandbox for agents. A sandbox combines [programs](#programs) that let an agent run code, work with files and call [actions](#register-an-action) the application provides.

An application can use the TypeScript, Zig or Rust SDK to register programs, configure the filesystem and [set permissions and resource limits](site/src/content/permissions.md) for each task.

For example, the [JavaScript program](#usage) enables **Code Mode**. The agent writes a single script that calls several actions and returns only the result the model needs.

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

Programs work together inside a sandbox. For example, a script can read a list of products, look up prices through a custom program and save the total to a file.

| Program | Description | Status |
| :--- | :--- | :--- |
| [JavaScript](#usage) | An interpreter for JavaScript and erasable TypeScript that lets scripts call other sandbox programs. | Built in by default |
| [Filesystem](bindings/ts/examples/files.ts) | A private workspace where the application and agent can read, write and share files across runs. | Built in by default |
| [Custom programs](#register-an-action) | Actions the application makes available to agents, such as searching a catalog or looking up a price. | Available |
| [Shell](specs/shell/000-overview/README.md) | A command interpreter for running utilities, connecting them with pipes and redirecting output to files. | Planned |
| [Python](specs/python/000-overview/README.md) | A Python interpreter that runs scripts inside the sandbox without a host Python installation. | Planned |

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
