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
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#programs--tools">Programs & Tools</a> · <a href="#comparison">Comparison</a>
</p>

## Overview

Zembed runs agent code inside an application, natively or in WebAssembly. The harness chooses the [machine's programs](specs/os-000-overview/), exposes tools and sets execution limits. The agent supplies code.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme and check the installed SDK version.
Show how to run agent-written JavaScript with one host tool and a fuel limit.
Use only APIs the installed version exports.
```

## Usage

Use Zembed’s JavaScript engine for **Code Mode**. An agent writes a script that calls tools, combines their results and returns just the answer to the harness.

```ts
/** Give a fresh JavaScript module access to one host call. @module */
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})
try {
  const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
  console.log(result.output)
} finally {
  await os.close()
}
```

The [TypeScript](bindings/ts/examples/os.ts), [Zig](examples/os.zig) and [Rust](bindings/rust/examples/os.rs) examples all return `42` as text. Each host callback runs with the harness's authority and must check its own inputs.

## Installation

The three SDKs share one [release](https://github.com/wevm/zembed/releases). Zig and Rust require Zig 0.17.1 on `PATH`.

```sh
# TypeScript.
npm install zembed

# Zig. Import the dependency's `sdk` module in build.zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed
```

Releases through v0.6.6 use the [standalone `Runtime`](bindings/ts/examples/basic.ts) instead of `Os`.

## Programs & Tools

**Programs** run source code or commands. Register each program in `Os.create`, then call `exec` on its namespace. **Coming soon** marks [proposed APIs](specs/os-001-kernel/README.md#program-admission).

| Program | Register | Run | Status |
| :--- | :--- | :--- | :--- |
| [JavaScript](#javascript) | `javascript()` | `os.js.exec({ source })` | Implemented |
| [Shell](#shell) | `shell()` | `os.sh.exec({ source })` | Coming soon |
| [Python](#python) | `python()` | `os.python.exec({ source })` | Coming soon |
| [Commands](#commands) | `command({ name, run })` | `os.command.exec({ name, args })` | Coming soon |

**Tools** perform individual actions. Register callbacks on JavaScript for agent code to call. Register file tools on the machine for the harness to call. Adding file tools does not expose them to JavaScript.

| Tool | Register | Caller | Status |
| :--- | :--- | :--- | :--- |
| [Host callback](#usage) | `javascript({ tools: { price } })` | JavaScript calls `await tools.price()` | Implemented |
| [File tools](#file-tools) | `tools: [files()]` | The harness calls `os.files.read({ path })` | Coming soon |

### JavaScript

Run JavaScript in an isolated [cell](specs/js-018-cells/). Use `text()` to send a result back to the harness.

```ts
// Return 42 as text.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({ programs: [javascript()] })
try {
  const result = await os.js.exec({ source: 'text(6 * 7)' })
  console.log(result.output)
} finally {
  await os.close()
}
```

### Shell

Use pipes and redirection to combine commands in [Zembed’s shell](specs/sh-000-overview/). Utilities such as `cat`, `grep` and `sort` will run without host executables.

```ts
// Coming soon. Write a greeting and read it back.
import { Os } from 'zembed'
import { shell } from 'zembed/programs'

const os = await Os.create({ programs: [shell()] })
try {
  const result = await os.sh.exec({ source: 'echo hello > message.txt && cat message.txt' })
  console.log(result.stdout)
} finally {
  await os.close()
}
```

### Python

Run scripts in [Zembed’s Python interpreter](specs/py-000-overview/). Python will share the shell’s workspace without a host Python installation.

```ts
// Coming soon. Print the sum of two numbers.
import { Os } from 'zembed'
import { python } from 'zembed/programs'

const os = await Os.create({ programs: [python()] })
try {
  const result = await os.python.exec({ source: 'print(sum([19, 23]))' })
  console.log(result.stdout)
} finally {
  await os.close()
}
```

### Commands

Run a registered command by name. Arguments go directly to the command without a shell.

```ts
// Coming soon. Register a host command without a shell.
import { Os } from 'zembed'
import { command } from 'zembed/programs'

const os = await Os.create({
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
try {
  const result = await os.command.exec({ name: 'greet' })
  console.log(result.stdout)
} finally {
  await os.close()
}
```

### File tools

The [file tools](specs/os-002-volume/README.md#file-surfaces) will support `read`, `glob`, `grep`, `write`, `edit` and `applyPatch` without an interpreter. An edit checks the version from the read so it cannot overwrite a newer change.

```ts
// Coming soon. Edit one file in the private workspace.
import { Os } from 'zembed'
import { files } from 'zembed/tools'

const os = await Os.create({
  files: { '/work/price.txt': '19' },
  tools: [files()],
})
try {
  const path = 'price.txt'
  const { version } = await os.files.read({ path })
  const result = await os.files.edit({ path, oldText: '19', newText: '21', ifVersion: version })
  console.log(result.status)
} finally {
  await os.close()
}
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

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
