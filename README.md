<h1 align="center">zembed</h1>

<p align="center">An embeddable JavaScript engine for durable execution.</p>

<p align="center">
  <a href="https://wevm.github.io/zembed/uphill/main/"><img alt="Uphill score" src="https://img.shields.io/endpoint?url=https%3A%2F%2Fwevm.github.io%2Fzembed%2Fuphill%2Fmain%2Fbadge.json"></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> · <a href="#quick-prompt">Quick Prompt</a> · <a href="#usage">Usage</a> · <a href="#concepts">Concepts</a> · <a href="#comparison">Comparison</a> · <a href="#walkthrough">Walkthrough</a>
</p>

## Overview

zembed is a small, dependency-free JavaScript engine written in Zig. It lets native and WebAssembly applications treat [execution as data](#execution-as-data).

Pause a script halfway through a loop. Store it in a database, resume it on another machine, or explore several outcomes from the same snapshot. The script needs no explicit checkpoints.

The host controls memory, execution budgets and I/O. The native interpreter can [speed up hot loops](#transient-tiering) without a JIT compiler or a change to the snapshot format.

A **cell** holds one JavaScript computation. In the [walkthrough](#walkthrough), `tools.lookup` asks the host for input and `text` emits output.

## Quick Prompt

```txt
Read https://github.com/wevm/zembed#readme, then show me how to run JavaScript in my application with zembed.
```

## Usage

Zig applications can import the engine directly. Other applications can load [`zembed-cell.wasm`](src/cell/wasm.zig) in a WASI runtime or exchange JSON lines with the [`zembed-cell`](src/cell/main.zig) process.

With Zig 0.17.1, run both examples from the repository root:

```sh
# Run evaluate.zig and cell.zig.
zig build examples
```

Use [`zembed`](examples/evaluate.zig) to call JavaScript functions from Zig. Use [`cell`](examples/cell.zig) to pause and resume a module that calls back into the host. The [walkthrough](#walkthrough) follows one call across two cells.

## Concepts

In Code Mode, an agent writes one script to combine several tool calls. In these examples, the host answers `tools.*` calls with sample data. The script sends only the result back through `text()`.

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

An optimized loop charges for the calls and branches it takes. The [fuel model](spec/cellrun/Fuel.lean) proves that splitting the same work across slices preserves its total cost.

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

At `shippedIds`, the snapshot holds many `{ id, due }` pairs. Consecutive order IDs and repeated ship dates produce small or zero differences.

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

This build writes snapshot 10 against realm image 8. The new tool prelude changes the realm hash. Finish image 7 jobs on their original engine before retiring it. A checksum detects corruption, but hosts must authenticate snapshots before loading them.

### Performance

zembed recorded the lowest median elapsed time and peak resident memory on all 26 [local workloads](bench/README.md). The result held in separate runs of eight and 16 rounds. The suite compares zembed with djs, Ibex and QuickJS. The design tables above cover QuickJS-NG instead.

These figures come from the 16-round run on one Linux x86-64 core. Each sample includes process startup, compilation, execution and exit. Peak RSS includes the engine and allocator.

| Workload | zembed | djs | Ibex | QuickJS |
| :--- | ---: | ---: | ---: | ---: |
| Cell startup | 1.13 ms | 2.16 ms | 10.03 ms | 2.09 ms |
| Numeric loop | 45.38 ms | 285.23 ms | 70.37 ms | 117.97 ms |
| Function calls | 8.48 ms | 14.39 ms | 16.32 ms | 9.89 ms |
| JSON | 29.71 ms | 50.95 ms | 39.78 ms | 103.99 ms |
| Schema validation | 11.96 ms | 51.38 ms | 17.96 ms | 29.37 ms |
| Generators | 2.15 ms | 46.83 ms | 21.56 ms | 10.15 ms |
| Array pipeline | 10.72 ms | 24.51 ms | 36.67 ms | 18.64 ms |
| Empty cell memory | 2.20 MiB | 4.89 MiB | 11.12 MiB | 3.90 MiB |
| Map churn memory | 3.55 MiB | 5.51 MiB | 16.26 MiB | 4.11 MiB |
| 100,000 live objects | 11.51 MiB | 12.65 MiB | 18.30 MiB | 13.76 MiB |

The [snapshot benchmark](bench/cell_snap.zig) keeps 20,000 objects live while a cell waits on a call. A fresh process restores the snapshot, settles the call and finishes the run.

| Operation | zembed | djs |
| :--- | ---: | ---: |
| Snapshot size | 296,474 bytes | 603,178 bytes |
| Restore and finish | 4.69 ms | 38.07 ms |

Run `zig build bench` for zembed alone. The [benchmark guide](bench/README.md) lists engine revisions and commands for the four-way comparison.

## Walkthrough

### Start a cell

A [cell](src/cell/cell.zig) holds one JavaScript computation. In [cell.zig](examples/cell.zig), `tools.lookup` asks the host for a value. `start` returns `.waiting`.

```zig
    // The host owns the core block until after close.
    const limits: cell_mod.Limits = .{ .memory_bytes = (1 << 20) + 17, .seed = 1 };
    const size = try cell_mod.Cell.memoryRequired(limits);
    const storage = try gpa.alignedAlloc(u8, .@"16", size);
    defer gpa.free(storage);
    var cell = try cell_mod.Cell.initInPlace(limits, storage);
    // `tools.lookup` is a nested call: the promise waits until the host resolves call 1.
    const source = "const n = await tools.lookup({ key: 'answer' }); text(`answer: ${n}`)";
    if (cell.start(cell_mod.empty_context, source) != .waiting) return error.Unexpected;
```

`Cell.open` reserves one block itself. `initInPlace` borrows a 16-byte aligned block and never remaps or frees host pages. Both keep source, reports, compiler scratch and snapshot output separate.

The image groups builtin code, register maps and strings before mutable objects. Linux maps the image privately for `open` when possible and copies it otherwise. Other targets read the immutable prefix directly from the template. Each cell owns its globals and prototypes.

### Save a snapshot

The host can now store the bytes and release the original cell.

```zig
    // The snapshot holds the whole paused cell, so the first cell can close.
    var snapshot: std.Io.Writer.Allocating = .init(gpa);
    defer snapshot.deinit();
    try cell.snapshot(&snapshot.writer);
    cell.close();
```

### Resume the cell

The host answers the original call. JavaScript continues from the `await` and emits `answer: 42`.

```zig
    var thawed = try cell_mod.Cell.thaw(.{}, snapshot.written());
    defer thawed.close();
    if (try thawed.resolve(1, "42", false) != .done) return error.Unexpected;
```

If a slice ends mid-loop, the cell returns `.paused`. Save the same kind of snapshot and call `proceed()` after thawing.

---

[Benchmarks](bench/README.md) · [Proofs](spec/) · [Contributing](AGENTS.md) · [djs](src/LICENSE-djs) · [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE)
