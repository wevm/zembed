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

Zembed runs agent code inside an application, natively or in WebAssembly. The harness chooses the [machine's programs](specs/core/000-overview/), exposes tools and sets execution limits. The agent supplies code.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to let an agent run code in my app.
```

## Usage

Use Zembed's JavaScript program for **Code Mode**. An agent writes a script that calls tools, combines their results and returns just the answer to the harness.

```ts
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})

const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
console.log(result.output)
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

## Programs

Register [programs](specs/core/001-kernel/README.md#program-admission) in `Os.create`, then call their methods on the machine.

| Program | Register | Description | Status |
| :--- | :--- | :--- | :---: |
| [JavaScript](#javascript) | `javascript` | An embedded JavaScript interpreter with [Code Mode](#usage) and resumable sessions. | ✅ |
| [Shell](#shell) | `sh` | An embedded shell with pipes, redirection and Unix utilities. | 🔜 |
| [Python](#python) | `python` | An embedded Python interpreter with a subset of the standard library. | 🔜 |
| [Commands](#commands) | `command` | Host functions with command names, arguments, standard streams and exit codes. | 🔜 |
| [Filesystem](#filesystem) | `fs` | A file API for the machine’s shared workspace, with byte and text operations. | 🔜 |

### JavaScript

In [Code Mode](#usage), JavaScript calls the tools the harness registers. Each `os.js.exec` starts a fresh [cell](specs/javascript/018-cells/). [`os.js.session.create()`](bindings/ts/examples/basic.ts) keeps variables across turns, while `os.js.spawn` and `os.js.restore` let the harness drive a cell manually.

```ts
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({ programs: [javascript()] })

const result = await os.js.exec({ source: 'text(6 * 7)' })
console.log(result.output)
```

### Shell

[Zembed’s shell](specs/shell/000-overview/) will include its own parser, builtins and utilities such as `cat`, `grep` and `sort`. It will run without host executables.

```ts
import { Os } from 'zembed'
import { sh } from 'zembed/programs'

await using os = await Os.create({ programs: [sh()] })

const result = await os.sh.exec({ source: 'echo hello > message.txt && cat message.txt' })
console.log(result.stdout)
```

### Python

[Zembed’s Python interpreter](specs/python/000-overview/) will run natively and in WebAssembly without a host Python installation. It will share the machine’s workspace with other programs.

```ts
import { Os } from 'zembed'
import { python } from 'zembed/programs'

await using os = await Os.create({ programs: [python()] })

const result = await os.py.exec({ source: 'print(sum([19, 23]))' })
console.log(result.stdout)
```

### Commands

`command()` will register a host function as a named command. [Direct calls](specs/core/001-kernel/README.md#direct-commands) and shell pipelines will share the same command registry. Zembed never searches the host’s `PATH`.

```ts
import { Os } from 'zembed'
import { command } from 'zembed/programs'

await using os = await Os.create({
  programs: [
    command({
      name: 'greet',
      async run(call) {
        await call.stdout('Hello!\n')
        return 0
      },
    }),
  ],
})

const result = await os.command.exec({ name: 'greet' })
console.log(result.stdout)
```

### Filesystem

The proposed [filesystem program](specs/core/002-volume/README.md#file-surfaces) exposes the machine’s shared workspace directly to the harness. `readText` returns a file reference that identifies the path, volume version and byte range. If the volume changes before `edit` commits, the edit returns `conflict` without writing.

```ts
import { Os } from 'zembed'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

const { file } = await os.fs.readText({ path: 'price.txt' })
const result = await os.fs.edit({ file, oldText: '19', newText: '21' })
console.log(result.status)
```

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

### Filesystem API

| Operation | [Zembed proposal](specs/core/002-volume/README.md#file-surfaces) · `os.fs` | [Embedded agentOS](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/packages/core/src/agent-os.ts#L2551-L2569) · `vm.filesystem` |
| :--- | :--- | :--- |
| Paths | [Absolute or relative to the view’s directory](specs/core/003-files/README.md#addressing-and-rights) | [Normalized absolute paths](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/packages/core/src/agent-os.ts#L4528-L4542) |
| Reads | `readFile` for bytes and `readText` for a range of lines | [`readFile` and `readFileRange`](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/packages/core/src/agent-os.ts#L4548-L4571) for bytes |
| Discovery | `readdir`, `glob` and `grep` | [`readdirRecursive` with depth and exclusion filters](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/packages/core/src/agent-os.ts#L4691-L4730) |
| Text edits | `edit` checks the original volume version at commit. | The caller edits the content. [`writeFile`](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/packages/core/src/agent-os.ts#L4573-L4579) takes a path and content without a version check. |
| Multiple files | `applyPatch` commits all changes on one volume or none. | [`writeFiles`](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/crates/vm/src/filesystem.rs#L255-L284) reports each result and continues after a file fails. |
| Mounts | [`Os.create` fixes the mount table](specs/core/002-volume/README.md#one-authoritative-view). | [`mount`, `unmount` and `listMounts`](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/packages/core/src/agent-os.ts#L4763-L4799) operate on a running VM. |

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
