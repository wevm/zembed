<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/zembed-white.svg">
    <img alt="zembed" src=".github/assets/zembed.svg" width="240">
  </picture>
</h1>

<p align="center">A resumable JavaScript engine for Code Mode.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://wevm.github.io/zembed/uphill/main/badges/score.svg"></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#concepts">Concepts</a> · <a href="#comparison">Comparison</a>
</p>

## Overview

Run agent-written JavaScript inside an app. Pause mid-loop, save the execution state, and resume in another process without starting over.

zembed runs each script in a **cell**. The host controls its memory, execution budget and I/O.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to run JavaScript in my application with zembed.
```

## Usage

The [TypeScript](bindings/ts/examples/basic.ts), [Rust](bindings/rust/examples/cell.rs) and [Zig](examples/sdk.zig) SDKs share one cell API. `runtime.run` drives a cell through tool calls, timers and CPU slices. The host supplies the tools and decides which writes to keep.

```ts
// Run a typed guest on the TypeScript host.
import { Runtime } from 'zembed'

const runtime = await Runtime.create({ typescript: true })
const result = await runtime.run({
  language: 'ts',
  source: `
    const greeting: string = await tools.greet(load('name'))
    store('greeting', greeting)
    text(greeting)
  `,
  stored: { name: 'Ada' },
  tools: { greet: (name) => `Hello, ${name}!` },
})
console.log(JSON.stringify(result))
```

### Build the hosts

The Zig SDK uses the `sdk` module. Rust links the native cell through Cargo with Zig 0.17.1 on `PATH`. TypeScript loads WebAssembly and accepts a precompiled module through `Runtime.create({ module })`.

```sh
# Run the native examples from the repository root.
zig build examples
cargo run --example cell

# Build both wasm variants with Binaryen and run the package example on Node 24.
zig build wasm wasm-ts
pnpm --dir bindings/ts install --frozen-lockfile
pnpm --dir bindings/ts build
pnpm --dir bindings/ts example
```

For direct access, Zig exposes the [`zembed`](examples/evaluate.zig) engine and the [low-level cell](examples/cell.zig). Other hosts can load the [WASI reactor](src/cell/wasm.zig) or exchange JSON lines with the [`zembed-cell`](src/cell/main.zig) process.

### Control execution

Use `runtime.start` for manual dispatch. Inspect `state.events` for new effects and `state.pending` for outstanding calls. At a wait, `resolve` or `reject` settles one call by ID. At a CPU pause, `proceed` spends another slice from the same budget.

```ts
// Save a waiting cell and answer its original call without dispatching it twice.
const cell = runtime.start({ source: `text(await tools.lookup())` })
const snapshot = cell.snapshot()
cell.close()
const restored = runtime.restore({ snapshot })
try {
  const call = restored.state.pending[0]
  if (!call) throw new Error('Expected a pending call.')
  console.log(JSON.stringify(restored.resolve({ id: call.id, value: 42 })))
} finally {
  restored.close()
}
```

Transfer snapshots between SDKs from the same revision. After restore from a CPU pause, outstanding calls reappear at the next wait. Keep a separate record of external effects. Restore never executes a host tool.

`run` permits 256 outstanding calls and 16 MiB of output. It returns `failed` for guest errors and stops on host cancellation. Manual hosts choose when to cancel or save a cell.

### Erasable TypeScript

`Cell.start` runs JavaScript. The [cell example](examples/cell.zig) opts into TypeScript for the initial module. The compiler erases types without checking values. A snapshot resumes compiled code with no second parse.

```zig
    // `tools.lookup` is a nested call: the promise waits until the host resolves call 1.
    const source = "const n: number = await tools.lookup({ key: 'answer' }); text(`answer: ${n}`)";
    const state = cell.startWithLanguage(cell_mod.empty_context, source, .ts);
```

Set `"language":"ts"` on a `zembed-cell` start request. `zig build wasm-ts` builds `zembed-cell-ts.wasm` with both `zcc_start_ts` and `zcc_start`. Both take the same arguments. The smaller `zig build wasm` artifact supports JavaScript alone.

Cells accept annotations, aliases, interfaces, tuples, generics, overloads, predicates, class modifiers, `as`, `satisfies`, `!`, angle casts and type-only imports and exports. Types include function, mapped, conditional and template literal types. Runtime enums, namespaces, parameter properties and JSX fall outside the subset. Dynamic code stays JavaScript.

## Concepts

The [specs](specs/) explain how zembed works, from the [register stack](specs/005-register-stack/)
to the [job queue](specs/011-promises/).

In Code Mode, an agent combines tool calls in one script. In these examples, the host answers `tools.*` calls with sample data. The script sends only the result back through `text()`.

### Execution as data

Most applications store the result of a computation. A zembed [snapshot](src/snapshot.zig) stores the computation itself, including its variables, call frames, pending work and remaining budget.

**A snapshot goes in. A snapshot comes out.**

$(S', O) = f(S, I)$

The host restores snapshot $S$ and supplies input $I$, such as a tool result. At the next pause or wait, it can save snapshot $S'$ alongside output $O$.

```text
                  input
                    |
                    v
              +-----------+
 snapshot A --|  execute  |-- snapshot B
              +-----------+
                    |
                    v
                  output
```

<details>
<summary>Example: validate a config change and wait for approval</summary>

```js
// Check the exact revision that the reviewer will see.
const config = await tools.readConfig({ service: 'checkout' }) // { rev: 42, replicas: 2 }
const patch = { service: 'checkout', base: config.rev, replicas: config.replicas + 1 }
const errors = await tools.validate(patch) // []
if (errors.length) text(errors)
else if (await tools.approve(patch)) text(await tools.apply(patch))
else text('No change')
```

The host can save the cell at `approve` and shut down. On approval, the cell submits the same patch without reading the config again.

</details>

### Preemptible snapshots

An `await` offers a natural place to pause. A long calculation might never reach one.

The host can limit a turn to a slice of work. When the slice ends, the cell can return `.paused` inside a loop or function call. The next worker restores the cell and calls `proceed()`.

```text
       Worker A                  Worker B
    +-------------+           +-------------+
    | i = 1       |           |             |
    |     .       |           |             |
    | i = 5000    |           |             |
    |     +-------+--snapshot-+-----+       |
    |             |           |     v       |
    |             |           | i = 5001    |
    |             |           |     .       |
    |             |           | i = 10000   |
    +-------------+           +-------------+
```

<details>
<summary>Example: count server errors by route across replicas</summary>

```js
// Each log line holds an HTTP status and a route, such as "503 /cart".
const files = await tools.listLogs({ deploy: 'v42' }) // ['east.log', 'west.log']
const failures = {}
for (const file of files) {
  const log = await tools.readLog({ file })
  for (const line of log.split('\n')) {
    const [status, route] = line.split(' ')
    if (status.startsWith('5')) failures[route] = (failures[route] ?? 0) + 1
  }
}
text(failures)
```

If each replica logs one `503 /cart`, the agent receives `{"/cart":2}`. A worker can resume halfway through a file with the counts intact.

</details>

### Portable execution

A native process and a WebAssembly instance use different memory addresses. A [snapshot](src/snapshot.zig) stores heap references as offsets and writes fields as little-endian words. No process pointer crosses the boundary.

```text
       Native process              WASI instance
      +--------------+            +--------------+
      | loop paused  |            | loop resumes |
      | base + 320   |            | base + 320   |
      +------+-------+            +------^-------+
             |                           |
             +----- snapshot: 320 -------+
```

Both hosts need a compatible snapshot format and the same [initial realm](#shared-realms). The receiving host supplies its own buffers and clock.

<details>
<summary>Example: move a release check from a laptop to a worker</summary>

```js
// Pin the build to the commit under review, even if the branch moves.
const sha = await tools.head({ pull: 218 }) // 'a31f07c'
const run = await tools.startBuild({ sha }) // 914
const jobs = await tools.waitForBuild({ run })
text({ sha, failed: jobs.filter(job => job.status === 'failed').map(job => job.name) })
```

The native host saves the cell at `waitForBuild`. A WASI worker supplies the job results for run 914 without starting another build.

</details>

### Fuel conservation

The host sets a total work budget in **fuel** and a slice for each turn. A shorter slice lets other cells run sooner. It should cost the script no extra fuel.

```text
                Same work, different schedules

 Whole     [============]                12 units
 Sliced    [====][====][====]            12 units
 Restored  [====][====] .... [====]      12 units
                        ^
                     snapshot
```

An optimized loop charges for the calls and branches it takes. The [fuel model](specs/018-cells/lean/Fuel.lean) proves that splitting the same work across slices preserves its total cost.

<details>
<summary>Example: flag teams over their travel budgets</summary>

```js
// Compare expenses and limits in cents. Return only the overages.
const month = '2026-11'
const teams = await tools.travelLimits({ month })
const over = []
for (const team of teams) {
  const charges = await tools.expenses({ team: team.id, month })
  const spent = charges.reduce((sum, charge) => sum + charge.cents, 0)
  if (spent > team.limit) over.push({ team: team.id, cents: spent - team.limit })
}
text(over)
```

For the same teams and charges, a host can split the sums across shorter slices without spending more fuel. The number of expense lookups stays the same.

</details>

### Shared realms

Every cell starts with a JavaScript environment, or **realm**. The [initial image](src/zembed.zig) holds builtin functions, prototypes and globals. Cells can share the same backing pages while each keeps its own changes.

```text
               Initial realm
          +----------------------+
          | Object  Array  Map   |
          | Promise  RegExp  ... |
          +----------------------+
              /       |       \
         +------+ +------+ +------+
         |  A   | |  B   | |  C   |  private changes
         +------+ +------+ +------+
```

Snapshots use the same starting point. Within the initial image, zembed writes only the 16-byte blocks that differ. It stores new heap objects separately.

<details>
<summary>Example: deduplicate blocked issues within each workspace</summary>

```js
// One cell per workspace. An issue can appear on several boards.
const boards = await tools.listBoards()
const blocked = new Set()
for (const board of boards) {
  const issues = await tools.blockedIssues({ board })
  for (const issue of issues) blocked.add(issue.id)
}
text([...blocked])
```

Two workspaces can both have issue 17. Their cells share the initial `Set` implementation, but each cell counts its own issue once.

</details>

### Shape-delta compression

A thousand records can have a thousand distinct IDs but the same difference between neighbors: one.

The [snapshot encoder](src/snapshot.zig) groups allocations by layout. It stores word differences from the previous allocation with the same header. [LZ77](src/lz.zig) then compresses the repeated patterns.

```text
              id       offset    active
 Record A     1000     64000       1
 Record B     1001     64064       1
 Record C     1002     64128       1
                    |
                    v
 Base         1000     64000       1
 Delta B        +1       +64       0
 Delta C        +1       +64       0
                    |
                    v
                   LZ77
```

The diagram illustrates the pattern with field values. The encoder works on heap words without inspecting JavaScript property names.

<details>
<summary>Example: find pending orders that never shipped</summary>

```js
// Keep only the fields needed to check fulfillment.
const orders = await tools.pendingOrders({ warehouse: 'SEA' })
const rows = orders.map(order => ({ id: order.id, due: order.shipBy }))
const shipped = new Set(await tools.shippedIds({ ids: rows.map(row => row.id) }))
text(rows.filter(row => !shipped.has(row.id)))
```

At `shippedIds`, the snapshot holds `{ id, due }` pairs. Consecutive order IDs and repeated ship dates produce small or zero differences.

</details>

### Frame-relative register windows

Each call has a **frame** on the same stack. The [interpreter](src/run.zig) adds the register number to the frame's base to find a stack slot:

```text
                   Shared stack
                 +-------------------+
Caller base A -> | Caller register 0 | A + 0
                 | Caller register 1 | A + 1
                 |        ...        |
                 +-------------------+
Callee base B -> | Callee register 0 | B + 0
                 | Callee register 1 | B + 1
                 |        ...        |
                 +-------------------+
```

The [compiler](src/registers.zig) records each instruction's register window relative to the frame's base. Switching bases lets the callee use register 0 without overwriting the caller's register 0.

<details>
<summary>Example: find the slowest service in a failed checkout</summary>

```js
// Each call compares one span against the slowest span so far.
function slower(a, b) {
  const duration = b.end - b.start
  return duration > a.end - a.start ? b : a
}
const trace = await tools.failedTrace({ route: '/checkout' }) // 'tr_82'
const spans = await tools.serviceSpans({ trace })
if (spans.length) text({ trace, service: spans.reduce(slower).service })
else text('No service spans')
```

The caller keeps `trace` live while `slower` uses its own slots for the two spans and their comparison. Each call returns the span to keep.

</details>

### Transient tiering

**The optimization is disposable. The computation is durable.**

The native interpreter builds temporary [register programs](src/loop.zig) for eligible hot loops. It can keep object fields in registers and skip intermediate allocations when no other code can observe them.

```text
             One batch of loop iterations

 Ordinary    [obj][obj][obj][obj][obj][obj]
 Optimized   [====== registers ======][obj]
                                        |
                                        v
                                 ordinary state
```

How does the next worker recover an object that the optimizer never built? For some loops, zembed reserves the last iteration of a batch for ordinary execution. The original instructions construct the object.

For variable costs, the [trace](src/trace.zig) holds one iteration back until the next passes its checks and fits the fuel budget. The snapshot keeps the program state and leaves the trace behind.

<details>
<summary>Example: estimate the impact of a shorter timeout</summary>

```js
// Count only requests that pass today but would fail under the proposal.
const limits = await tools.timeoutChange({ service: 'search' }) // { from: 800, to: 500 }
const samples = await tools.latenciesMs({ service: 'search' }) // [90, 500, 620, 800, 920]
let affected = 0
for (let i = 0; i < samples.length; i++) {
  const ms = samples[i]
  if (ms > limits.to && ms <= limits.from) affected++
}
text({ affected, total: samples.length }) // { affected: 2, total: 5 }
```

On a long sample, the native interpreter can optimize a hot loop. A new worker needs only the saved loop state and data to finish the count.

</details>

## Comparison

### Execution and persistence

| Capability | [zembed](src/snapshot.zig) | [djs](https://github.com/earendil-works/djs/blob/21eda41a/ARCH.md) | [Ibex](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/snapshot.rs) | [QuickJS-NG](https://github.com/quickjs-ng/quickjs/blob/a71d444b/quickjs.h) |
| :--- | :---: | :---: | :---: | :---: |
| Durable mid-loop snapshots | ✅ | ❌ | ❌ | ❌ |
| Mid-loop serialization | ✅ | ✅¹ | ❌ | ❌ |
| In-memory preemption | ✅ | ✅ | ✅ | ❌ |
| Fuel budgets | ✅ | ✅ | ✅ | ❌ |
| Realm snapshots | ✅ | ✅ | ✅ | ❌ |
| Object graph serialization | ✅ | ✅ | ✅ | ✅ |

¹ djs can restore a [same-build memory image](https://github.com/earendil-works/djs/blob/21eda41a/crates/djs-core/src/vm/mod.rs) mid-loop. Its durable snapshots require an idle point. zembed resumes mid-loop without recompiling the script on compatible hosts.

### Engine design

| Design | zembed | djs | Ibex | QuickJS-NG |
| :--- | :--- | :--- | :--- | :--- |
| Implementation | Zig | Rust | Rust and C | C |
| Interpreter | [Frame-relative register windows](src/registers.zig) | Stack | [Registers](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/dispatch.c) | Stack |
| Garbage collection | [Mark and compact](src/gc.zig) | Mark and compact | [Generational](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-heap/src/gc.rs) | Reference counting with cycle collection |
| Execution limits | Pause or fail | Return to host | Pause | Throw on interrupt |

Each instruction names its operands through a fixed window in its frame. Native and Wasm use the same windows, including across a pause. The [collector](src/liveness.zig) drops references in locals that no continuation reads.

### Performance

zembed recorded the lowest median elapsed time and peak resident memory on all 26 [local workloads](bench/README.md).
The suite compares zembed with djs, Ibex and QuickJS. The design tables above cover QuickJS-NG instead.

These figures come from the 16-round run on one Linux x86-64 core. Each sample includes process startup, compilation, execution and exit. Peak RSS includes the engine and allocator.

Each percentage compares unrounded medians and uses the lowest result among the other engines as its baseline.

| Workload | zembed | djs | Ibex | QuickJS | zembed vs best alternative |
| :--- | ---: | ---: | ---: | ---: | :--- |
| Cell startup | 0.96 ms | 2.03 ms | 9.83 ms | 1.95 ms | 51% less time vs QuickJS |
| Numeric loop | 1.33 ms | 269.22 ms | 79.92 ms | 121.00 ms | 98% less time vs Ibex |
| Function calls | 7.53 ms | 13.35 ms | 14.93 ms | 8.03 ms | 6% less time vs QuickJS |
| JSON | 25.97 ms | 50.22 ms | 37.07 ms | 92.24 ms | 30% less time vs Ibex |
| Schema validation | 11.43 ms | 44.69 ms | 17.22 ms | 26.35 ms | 34% less time vs Ibex |
| Generators | 2.29 ms | 43.92 ms | 22.95 ms | 9.71 ms | 76% less time vs QuickJS |
| Array pipeline | 10.72 ms | 21.70 ms | 32.28 ms | 16.89 ms | 37% less time vs QuickJS |
| Map churn | 19.04 ms | 49.16 ms | 22.59 ms | 19.39 ms | 2% less time vs QuickJS |
| 16 MiB buffer | 6.34 ms | 11.10 ms | 15.68 ms | 8.86 ms | 28% less time vs QuickJS |
| Empty cell memory | 2.12 MiB | 4.95 MiB | 11.08 MiB | 3.91 MiB | 46% less memory vs QuickJS |
| Map churn memory | 3.54 MiB | 5.61 MiB | 16.31 MiB | 4.11 MiB | 14% less memory vs QuickJS |
| 100,000 live objects | 11.43 MiB | 12.71 MiB | 18.33 MiB | 13.77 MiB | 10% less memory vs djs |

The [snapshot benchmark](bench/cell_snap.zig) keeps 20,000 objects live while a cell waits on a call. A fresh process restores the snapshot, settles the call and finishes the run.

| Operation | zembed | djs | zembed vs best alternative |
| :--- | ---: | ---: | :--- |
| Snapshot size | 298,415 bytes | 603,178 bytes | 51% fewer bytes vs djs |
| Restore and finish | 4.50 ms | 34.92 ms | 87% less time vs djs |

Run `zig build bench` for zembed alone. The [benchmark guide](bench/README.md) lists engine revisions and commands for the four-way comparison.

---

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](src/LICENSE-djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
