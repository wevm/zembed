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
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#installation">Installation</a> · <a href="#concepts">Concepts</a> · <a href="#comparison">Comparison</a>
</p>

## Overview

Run agent-written JavaScript inside an app. Pause mid-loop, save the execution state, and resume in another process without starting over.

zembed runs each script in a **cell**. The host controls its memory, execution budget and I/O.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to run JavaScript in my application with zembed.
```

## Usage

Set tools, limits and built-in grants on `Runtime.create`. Each run inherits those settings and can restrict them further.

```ts
// Run a cell with one tool.
import { Runtime } from 'zembed'

const runtime = await Runtime.create({
  limits: { maxChecks: 1000 },
  tools: { greet: (name) => `Hello, ${name}!` },
})
const result = await runtime.exec({ source: `text(await tools.greet('Ada'))` })
console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]
```

`exec` replaces `run` and drives execution to a result. `spawn` replaces `start` and returns a handle for manual `proceed`, `resolve` and `reject` calls. Neither method grants access to host resources by default.

`result.stored` contains only the current call's writes. Merge them into the host's existing values to retain unchanged entries.

## Installation

The [TypeScript](bindings/ts/examples/basic.ts), [Zig](examples/sdk.zig) and [Rust](bindings/rust/examples/cell.rs) SDKs share one [release](https://github.com/wevm/zembed/releases). Zig and Rust require Zig 0.17.1 on `PATH`.

```sh
# TypeScript (npm, from the first release).
npm install zembed

# Zig. Import the dependency's `sdk` module in build.zig.
zig fetch --save git+https://github.com/wevm/zembed.git

# Rust.
cargo add --git https://github.com/wevm/zembed zembed
```

On `wasm32-unknown-unknown`, install [`WasmHost`](bindings/rust/examples/cell.rs) with two clocks and a seed source before a cell starts.
Drive timers through `Runtime::spawn` and `Cell::resolve`. On this target `Runtime::exec` returns `Error::Timer` for pending timers.

## Concepts

The [specs](specs/) explain how zembed works, from the [register stack](specs/005-register-stack/)
to the [job queue](specs/011-promises/). Below are some worth highlighting.

### Persistent sessions

`runtime.exec` and `runtime.spawn` start fresh realms. A session accepts successive scripts with top-level `await` in one realm, including after restore. See the [TypeScript](bindings/ts/examples/basic.ts), [Zig](examples/sdk.zig) and [Rust](bindings/rust/examples/session.rs) examples.

```ts
// Save a closure, then call it from fresh source after restore.
import { Runtime } from 'zembed'

const runtime = await Runtime.create()
const session = runtime.sessions.open()
await session.exec({ source: 'let n = await Promise.resolve(41); const next = () => ++n' })
const snapshot = session.snapshot()
session.close()
const restored = runtime.sessions.restore({ snapshot })
try {
  console.log((await restored.exec({ source: 'text(next())' })).output) // 42
} finally {
  restored.close()
}
```

Only an idle session accepts fresh source. After a pause or wait, resume `session.current` and settle journaled calls without repeating their effects. Save grants, limits and host inputs alongside the checkpoint. Restore with the same or narrower policy.

```zig
    // Settle the original echo call without dispatching it again.
    var session = try runtime.sessions().restore(bytes.written());
    defer session.deinit();
    var turn = session.current() orelse return error.Unexpected;
    defer turn.deinit();
    if (turn.state().events.len != 0 or turn.state().pending.len != 1) return error.Unexpected;
    const call = turn.state().pending[0];
    if (!std.mem.eql(u8, call.input, "41")) return error.Unexpected;
    try turn.resolve(.{ .id = call.id, .value = call.input });
```

Each turn starts with fresh fuel and shares the session's fixed heap and storage allowance. Budget separately for compiler scratch, reports, snapshot copies and host data. A throw preserves earlier mutations. After exhaustion or abandonment, restore a prior checkpoint explicitly.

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

#### Libraries and host permissions

The default image serves `esnext`. `web` adds Web APIs and `node` includes both plus a subset of Node modules. Build with `zig build -Dlib=node`, enable the `node` Cargo feature or select `lib: ['node']` in TypeScript.

The [sandbox contract](specs/032-sandbox/) separates custom tools from built-in permissions. Node starts with private files and a synthetic environment. A workspace provider must confine resolved paths to its grants. Custom tools enforce their own policy.

#### Custom images

Pass `-Dimage-script` once per trusted JavaScript file, in execution order. The builder runs each script once before it records the image. Bundle module imports into a classic script first. Use `globalThis` for shared names and call `tools` only from a running cell.

```sh
# Install the ledger from examples/image.js and run a cell against it.
zig build -Dimage-script=examples/image.js -Dimage-contract=ledger-1
echo '{"id":"a","source":"text(ledger.add(7))"}' | zig-out/bin/zembed-cell
```

For Rust, set `ZEMBED_IMAGE_SCRIPTS` to absolute paths separated by the platform path separator and `ZEMBED_IMAGE_CONTRACT` to the host contract ID. For TypeScript, build `zig build wasm` with the same flags and pass the compiled module to `Runtime.create`.

For a Rust library that owns the image, enable `external-image` on `zembed`. This skips the default link step. The library's `build.rs` must run `zig build rust` in `DEP_ZEMBED_ROOT` with the image flags and link the resulting static library. Only one crate can supply the image per binary.

Keep setup synchronous and deterministic. Setup shares 10 million fuel units and a 16 MiB heap, with at most 4 MiB per script. The builder rejects queued jobs, clock reads and calls to `Math.random`. Supply time, entropy and session data at run time.

To serve bundled modules, assign an async function to `globalThis.__zembedImport` during setup. The builder removes the global and keeps the function. A cell's `import(specifier, options)` calls it with those arguments. The function must return a promise for the module namespace. The cell never reads module files.

During setup, a script can capture `globalThis.__zembedSha256`. It hashes the bytes of a `Uint8Array` view and returns a fresh 32-byte `Uint8Array`. The builder removes the global before cells run.

Change the contract ID when tool semantics change. Restore requires matching script bytes, order, contract and base heap. Keep the matching build for outstanding snapshots. `zig build test-image` runs the [ledger](examples/image.js) across native and Wasm [processes](examples/image.zig).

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

[Benchmarks](bench/README.md) · [Specs](specs/) · [Contributing](AGENTS.md) · [djs](src/LICENSE-djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
