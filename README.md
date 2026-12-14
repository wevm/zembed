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

Zembed runs agent code inside an application, natively or in WebAssembly. The harness chooses the programs, exposes tools and sets execution limits. The agent supplies code.

`Os` starts with JavaScript for **Code Mode**. An agent can call several tools, combine their results and return just the answer in one run. The [OS design](https://github.com/wevm/zembed/pull/4) extends that model to a shell, Python and file tools in one private workspace.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme and check the installed SDK version.
Show how to run agent-written JavaScript with one host tool and a fuel limit.
Use only APIs the installed version exports.
```

## Usage

Register `price` once. The agent can call `tools.price()` without access to the host's other functions.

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

The `Os` examples require [the JavaScript branch](https://github.com/wevm/zembed/pull/12). Releases through v0.6.6 expose the [standalone `Runtime`](bindings/ts/examples/basic.ts).

## Programs

Each interpreter has its own namespace. The **Coming soon** examples preview the [proposed API](https://github.com/wevm/zembed/tree/spec/os-contracts/specs/033-kernel).

| Program | Register | Run | Status |
| :--- | :--- | :--- | :--- |
| [JavaScript](#javascript) | `javascript()` | `os.js.exec({ source })` | Fresh runs on this branch |
| [JavaScript sessions](#javascript-sessions-coming-soon) | `javascript()` | `os.js.session.create()` | Coming soon |
| [Shell and utilities](#shell-and-command-line-tools-coming-soon) | `psh()` | `os.psh.exec({ source })` | Coming soon |
| [Python](#python-coming-soon) | `python()` | `os.python.exec({ source })` | Coming soon |
| [Custom commands](#custom-commands-coming-soon) | `command({ name, run })` | `os.exec({ command: name })` | Coming soon |

### JavaScript

Each `os.js.exec` starts a fresh [cell](specs/018-cells/) with new globals, zero clocks and a fixed random seed. Use `os.scope` to share a narrower view without changing the owner.

```ts
// Run a calculation without the price lookup.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({ programs: [javascript({ tools: { price: () => 21 } })] })
try {
  const view = os.scope({ programs: ['js'], tools: [] })
  const result = await view.js.exec({ source: 'text(6 * 7)', limits: { fuel: 100_000 } })
  console.log(result.output) // [{ type: 'text', text: '42' }]
} finally {
  await os.close()
}
```

`scope` and `exec` inherit each omitted list. An empty list removes all names in that category. Neither call can add a program, replace a tool or raise a limit.

<details>
<summary>Zig: restrict a view to one tool</summary>

The [Zig example](examples/os.zig) registers `price` and `hold`. Only the owner can close the machine and cancel all active runs.

```zig
    // Drop hold before sharing the view.
    const view = try os.scope(.{ .tools = &.{"price"} });
    var result = try view.js.exec(.{ .source = "text(2 * await tools.price())" });
    defer result.deinit();
```

</details>

#### JavaScript sessions (Coming soon)

The proposed `os.js.session.create()` keeps JavaScript variables across turns. The standalone [`Runtime`](bindings/ts/examples/basic.ts) already supports TypeScript, sessions and [snapshots](specs/015-snapshots/).

```ts
// Proposed API. Save a counter and resume it in the next turn.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({ programs: [javascript()] })
try {
  const session = os.js.session.create()
  await session.exec({ source: 'globalThis.count = 40' })
  const snapshot = session.snapshot()
  session.close()

  const resumed = os.js.session.restore({ snapshot })
  const result = await resumed.exec({ source: 'text(globalThis.count + 2)' })
  console.log(result.output) // [{ type: 'text', text: '42' }]
  resumed.close()
} finally {
  await os.close()
}
```

### Shell and command-line tools (Coming soon)

The proposed shell uses [psh](https://github.com/earendil-works/psh) to interpret pipelines and redirections. The shell and file tools share `/work` without access to the host shell or its `PATH`.

```ts
// Proposed API. Sort a file in the shell and read it through the file tools.
import { Os } from 'zembed'
import { psh } from 'zembed/programs'
import { files } from 'zembed/tools'

const os = await Os.create({
  files: { '/work/names.txt': 'Zoe\nAda\n' },
  programs: [psh()],
  tools: [files()],
})
try {
  const result = await os.psh.exec({ source: 'sort names.txt > sorted.txt' })
  if (result.status !== 'exited' || result.code !== 0) throw new Error(result.stderr)
  const { text } = await os.files.read({ path: 'sorted.txt' })
  console.log(text) // "Ada\nZoe\n"
} finally {
  await os.close()
}
```

For a single command, `os.exec({ command: 'sort', args: ['names.txt'] })` passes arguments literally. The proposal covers the utilities the program registers, without promising full Bash or GNU compatibility.

### Python (Coming soon)

The proposed Python program loads [RustPython](https://github.com/RustPython/RustPython) separately. It reads the same workspace as the shell. The design targets a subset of Python modules, without promising CPython or native extension compatibility.

```ts
// Proposed API. Sum the prices in a workspace file.
import { Os } from 'zembed'
import { python } from 'zembed/programs'

const os = await Os.create({
  files: { '/work/prices.txt': '19\n23\n' },
  programs: [python()],
})
try {
  const result = await os.python.exec({ source: 'print(sum(map(int, open("prices.txt"))))' })
  console.log(result.stdout) // "42\n"
} finally {
  await os.close()
}
```

### Custom commands (Coming soon)

The proposed `command` helper lets the harness register its own commands. A trusted host handler receives the job's arguments, streams and scoped filesystem. It runs outside the guest sandbox.

```ts
// Proposed API. Register a command without installing a shell.
import { Os } from 'zembed'
import { command } from 'zembed/programs'

const os = await Os.create({
  files: { '/work/a.txt': 'a', '/work/b.txt': 'b' },
  programs: [
    command({
      name: 'count',
      async run(call) {
        const entries = await call.fs.readDir({ path: call.cwd })
        await call.stdout(`${entries.length}\n`)
        return 0
      },
    }),
  ],
})
try {
  const result = await os.exec({ command: 'count' })
  console.log(result.stdout) // "2\n"
} finally {
  await os.close()
}
```

## Comparison

### JavaScript

The standalone runtime can pause a loop, save the cell and resume it on a compatible host. The snapshot includes pending calls and remaining fuel.

| Engine | Execution limits | What can move to another process |
| :--- | :--- | :--- |
| [zembed](specs/015-snapshots/) | Fuel, pause or fail | A paused or waiting cell, including across native and Wasm hosts |
| [djs](https://github.com/earendil-works/djs/blob/21eda41a/ARCH.md) | Fuel, return to host | A durable snapshot at idle or a same-build memory image mid-loop |
| [Ibex](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/snapshot.rs) | Fuel, pause | A realm snapshot without an active loop |
| [QuickJS-NG](https://github.com/quickjs-ng/quickjs/blob/a71d444b/quickjs.h) | Interrupt handler | A serialized object graph |

The [Code Mode benchmarks](bench/README.md) compare engines, excluding the `Os` wrapper. Each engine ran 29 scripts 12 times on the same Linux x86-64 core. All 1,392 runs matched the expected output.

| Lowest median across 29 scripts | zembed `780eaa2` | djs `21eda41a` | Ibex `97a44c3` | QuickJS `1febd3c` |
| :--- | ---: | ---: | ---: | ---: |
| CPU time | 27 | 0 | 2 | 0 |
| Elapsed time | 27 | 0 | 2 | 0 |
| Peak resident memory | 28 | 0 | 0 | 1 |

The [engine specs](specs/) cover [fuel](specs/013-fuel/), [portable snapshots](specs/015-snapshots/), [custom images](specs/029-realm-images/#custom-images) and [sandbox grants](specs/032-sandbox/).

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](https://github.com/earendil-works/djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
