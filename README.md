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

A **cell** holds one JavaScript computation. In the examples below, `tools` calls ask the host for input and `text` emits output.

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
<summary>Example: compare three timeout settings against the same traffic</summary>

An agent needs to predict how many requests each timeout would cut short. The host returns a fixed sample from each replica.

```js
// Read both replicas once, before the host chooses a timeout.
const east = await tools.latencies({ region: 'east' }) // [80, 250, 900]
const west = await tools.latencies({ region: 'west' }) // [120, 400, 650]
const samples = east.concat(west)
const timeout = await tools.timeoutMs()
text(samples.filter(ms => ms > timeout).length)
```

The host saves one snapshot at `timeoutMs` and restores it three times. Each copy receives a different answer to the same pending call.

```text
           six requests
                  |
               snapshot
              /   |    \
            250  500   1000   timeout (ms)
             |    |     |
             3    2     0     requests over the limit
```

**Why it matters.** All three comparisons use the same traffic, even if new requests arrive. No branch queries the replicas again.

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
<summary>Example: count server errors across log files</summary>

An agent scans logs for 5xx responses after a deployment. One large file can exhaust a worker's slice.

```js
// The host returns one HTTP status and path per line.
const files = await tools.listLogs({ deploy: 'v42' })
const errors = {}
for (const file of files) {
  const log = await tools.readLog({ file })
  for (const line of log.split('\n')) {
    const [status, path] = line.split(' ')
    if (status.startsWith('5')) errors[path] = (errors[path] || 0) + 1
  }
}
text(errors)
```

For example, `api.log` contains `503 /cart` and `200 /pay`. `worker.log` contains `502 /cart`. The cell returns `{"/cart":2}`.

**Why it matters.** The inner loop has no `await`. A new worker can resume mid-file without fetching the log again or counting a line twice.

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
<summary>Example: hand off a pull request review</summary>

A native worker lists changed files. A WASI worker takes over while the cell waits for the first diff.

```js
// Fetch diffs only for database migrations.
const files = await tools.changedFiles({ pr: 42 }) // ['README.md', 'db/042.sql']
for (const path of files) {
  if (!path.endsWith('.sql')) continue
  const diff = await tools.diff({ pr: 42, path })
  if (/^\+.*DROP COLUMN/im.test(diff)) text(path)
}
```

For `+ALTER TABLE users DROP COLUMN fax`, the new worker emits `db/042.sql`.

The [migration test](tests/migration/check.mjs) checks both directions with a [separate program](tests/migration/main.zig). Each source process exits before the destination starts. The test compares the result with an uninterrupted run.

**Why it matters.** The destination needs the snapshot bytes and a compatible engine. It has no access to the original process or its call stack.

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
<summary>Example: find failed CI jobs that may pass on retry</summary>

An agent checks failed jobs for network errors. Suppose one long log needs six fuel units for a match, but the scheduler allows four per turn.

```js
// Return only the IDs of jobs with a network error.
const jobs = await tools.failedJobs({ run: 81 }) // [12, 15]
for (const id of jobs) {
  const log = await tools.jobLog({ id })
  if (/connection refused|network timeout/i.test(log)) text(id)
}
```

Restarting the match each turn could prevent progress. Instead, zembed finishes the match and [charges the overdraft](src/cell/cellrun.zig) against the remaining budget.

| Illustrative budget | Fuel units |
| :--- | ---: |
| Before the match | 12 |
| Current slice | 4 |
| Additional cost of the match | 2 |
| After the match | 6 |

**Why it matters.** The platform can shorten turns under load without giving long matches a discount. Fuel measures engine work separately from host calls or elapsed time.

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
<summary>Example: deduplicate alerts per repository</summary>

Each repository has a cell that routes build failures to its maintainers. Both `api` and `web` can report a failure for build 42.

```js
// Send one alert per build in this batch, even if several jobs fail.
const builds = new Set()
const failures = await tools.failedBuilds() // [42, 42, 43]
for (const build of failures) {
  if (builds.has(build)) continue
  builds.add(build)
  await tools.notifyMaintainers({ build })
}
```

The [Linux fleet benchmark](bench/README.md#memory-across-cells) gives each cell a distinct prototype property and checks isolation. It measures proportional set size (PSS), which divides shared pages among their mappings.

| 10,000 cells | Separate copies | Shared image |
| :--- | ---: | ---: |
| Waiting on host calls | 5,583 MiB | 591 MiB |
| After recycling | 5,591 MiB | 552 MiB |

**Why it matters.** The cells share the builtin `Set` implementation. An alert for build 42 in `api` cannot suppress the alert in `web`.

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
<summary>Example: look up failed requests in an archive</summary>

An agent needs the traces for failed requests. The archive stores one 64-byte entry per request in ID order, starting at zero.

```js
// Keep only the byte ranges the archive needs to read.
const ids = await tools.failedRequestIds({ run: 81 }) // [1000, 1001, 1002]
const ranges = ids.map(id => ({ id, offset: id * 64, length: 64 }))
const archive = await tools.locateArchive({ run: 81 })
text(await tools.readRanges({ archive, ranges }))
```

**Why it matters.** While `locateArchive` waits, the snapshot holds three ranges with offsets 64000, 64064 and 64128. The encoder can exploit that spacing without a custom format.

</details>

### Frame-relative register windows

Each function call has a **frame**. Its registers are numbered slots for arguments, locals and temporary values. The [interpreter](src/run.zig) counts from the frame's base, so register 0 can hold a different value in each call.

The [compiler](src/registers.zig) records where each instruction's window ends relative to that base. For an ordinary function call, the first argument already sits where the callee's window starts.

When `remaining(500, 30)` calls `cost(30)`, both frames use the same stack. Each frame counts register 0 from its own base:

```text
                            Stack during cost(30)
                            +---------------------+
remaining base A --> A + 0  | budget  = 500       | remaining register 0
                     A + 1  | minutes = 30        | remaining register 1
                            |         ...         |
                            | cost (then 240)     | return slot
                            +---------------------+
     cost base B --> B + 0  | minutes = 30        | cost register 0
                            +---------------------+
```

<details>
<summary>Example: check how much of a build budget remains</summary>

An agent reads a project's budget and its latest build time. The runner costs 8 cents per minute.

```js
// Keep the budget in cents while the helper prices the build.
function cost(minutes) {
  return minutes * 8
}
function remaining(budget, minutes) {
  return budget - cost(minutes)
}
const budget = await tools.budgetCents({ project: 'api' }) // 500
const minutes = await tools.buildMinutes({ project: 'api' }) // 30
text(remaining(budget, minutes)) // 260
```

**Why it matters.** If the cell pauses inside `cost`, the caller still holds 500 for the subtraction. When `cost` returns, the interpreter puts 240 in the caller's result slot. `remaining` subtracts 240 from 500 and returns 260.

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
<summary>Example: validate a configuration change before a rollout</summary>

An agent proposes a longer staging timeout. It checks each service's limit before it saves the change.

```js
// A single incompatible service blocks the change.
const current = await tools.readTimeout({ env: 'staging' }) // 1500
const limits = await tools.serviceLimits({ env: 'staging' }) // [5000, 2500]
const ms = current * 2
if (limits.length && limits.every(limit => ms <= limit)) {
  await tools.saveTimeout({ env: 'staging', ms })
  text(await tools.readTimeout({ env: 'staging' }))
} else text('Blocked')
```

The [predicate fast path](src/array_loop.zig) checks the actual `every` method and callback instructions. If a check fails, ordinary JavaScript takes over.

**Why it matters.** The 2,500 ms limit blocks the 3,000 ms draft. In a large fleet, one rollout can run the same predicate thousands of times. A later worker needs the draft and limits, not the optimized code.

</details>

### Execution invariants

Two cells can print the same answer and still disagree about how much fuel remains. A restart might expose the difference only after the next host call.

The [simulator](tests/sim/zjs.zig) checks a **snapshot fixed point**. It restores a snapshot and immediately saves it again, before the script takes another step. The two snapshots must match byte for byte.

```text
 Snapshot A --------> restore --------> save --------> Snapshot B
     |                                                     |
     +------------------- identical bytes -----------------+
```

| Method | What it checks |
| :--- | :--- |
| [Lean](spec/cellrun/Execution.lean) | Proves properties of register execution, reconstruction and snapshots in the model. |
| [TLA+](spec/) | Checks the cell protocol, job queue and module evaluation within declared bounds. |
| [Simulation](tests/sim/zjs.zig) | Compares real runs across pauses, restores, garbage collections and allocation failures. |

The proofs cover the models. For example, Lean proves when one ordinary iteration suffices to reconstruct a record. The implementation must still recognize an eligible loop correctly.

<details>
<summary>Example: reconcile a payout after a worker restart</summary>

An agent checks a payout against the ledger after refunds. The worker saves the cell while it waits for the bank.

```js
// Report only the discrepancy in cents.
const payout = 'p_42'
const entries = await tools.ledger({ payout }) // [5000, -700, 200]
const expected = entries.reduce((sum, cents) => sum + cents, 0)
const settled = await tools.settlement({ payout }) // 4400
text(expected - settled) // 100
```

The host can compare the snapshot bytes before it supplies the settlement amount. It can also compare the final report and remaining fuel with an uninterrupted run.

**Why it matters.** A correct balance alone cannot reveal a reset budget. The host still owns external effects and must prevent duplicate payments independently of the snapshot.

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

Snapshot 10 requires realm image 7. Keep older jobs on their original engine until they finish. A checksum detects corruption, but hosts must authenticate snapshots before loading them.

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
