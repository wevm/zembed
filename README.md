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
<summary>Example: branching a simulation</summary>

A reservoir model simulates a million hours of rainfall and demand. Three release policies must start with exactly the same water level and history.

```js
// Run the common history before asking the host for a policy.
let water = 500
for (let hour = 0; hour < 1_000_000; hour++) {
  const rain = Math.random() * 10
  water = Math.max(0, Math.min(1000, water + rain - 5))
}
const release = await tools.chooseRelease()
text(Math.max(0, water - release))
```

The host saves one snapshot at `chooseRelease` and restores it three times. Each copy receives a different answer to the same pending call.

```text
           1,000,000 hours
                  |
               snapshot
              /   |    \
             0    10    25    release
             |    |     |
             A    B     C     outcomes
```

**Why it matters.** Each branch inherits the same history and random state. The application runs the expensive part once and needs no custom serializer for the model.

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
<summary>Example: outliving a serverless request</summary>

Suppose a risk calculation takes ten minutes, but the platform limits requests to 30 seconds. The calculation never reaches an `await`.

```js
// Count losses across a million trials without a checkpoint in the script.
let losses = 0
for (let trial = 0; trial < 1_000_000; trial++) {
  let balance = 10
  for (let day = 0; day < 365; day++) balance += Math.random() < 0.5 ? -1 : 1
  if (balance < 0) losses++
}
text(losses)
```

The host runs short slices and checks its deadline between them. It leaves time to save the cell and enqueue the next request. A slice limits work, not elapsed seconds.

**Why it matters.** The next request can resume partway through a trial. The script needs no separate protocol to save the day, balance and loss count.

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
<summary>Example: moving a calculation between native and WebAssembly</summary>

A native worker starts a batch calculation. A WASI worker takes over while the script still holds a generator, a partial sum and a pending exception handler.

The [migration test](tests/migration/check.mjs) runs the [same program](tests/migration/main.zig) in both directions. Each source process exits before the destination starts. The test compares the result with an uninterrupted run.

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
<summary>Example: metering customer code</summary>

A platform lets customers filter events with regular expressions. One large event needs six fuel units for a match, but the scheduler allows four per turn.

```js
// Match customer events, including messages longer than a typical slice can cover.
const events = await tools.events()
text(events.filter(event => /timeout|connection refused/i.test(event.message)).length)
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
<summary>Example: hosting 10,000 independent plugins</summary>

Each customer runs a plugin with its own event counter. Most plugins spend their time waiting for the next event.

```js
// Each cell keeps its own counter across host calls.
let deliveries = 0
while (true) {
  const event = await tools.nextEvent()
  await tools.deliver({ event, sequence: ++deliveries })
}
```

The [Linux fleet benchmark](bench/README.md#memory-across-cells) gives each cell a distinct prototype property and checks isolation. It measures proportional set size (PSS), which divides shared pages among their mappings.

| 10,000 cells | Separate copies | Shared image |
| :--- | ---: | ---: |
| Waiting on host calls | 5,583 MiB | 591 MiB |
| After recycling | 5,591 MiB | 552 MiB |

**Why it matters.** The host can keep thousands of independent cells in memory. It can also release a waiting cell without writing a full copy of the builtins to storage.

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
<summary>Example: checkpointing a data pipeline</summary>

A pipeline builds an index of fixed-width records. The host saves the index while the script waits for a batch of record IDs to look up.

```js
// Keep the index live across the request for the next batch.
const records = []
for (let id = 0; id < 20_000; id++) {
  records.push({ id, offset: id * 64, active: true })
}
const ids = await tools.fetchBatch()
text(ids.map(id => records[id].offset).join(','))
```

**Why it matters.** The index stays in ordinary JavaScript objects. The pipeline needs no separate binary format to exploit the regular spacing of its records.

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
<summary>Example: accelerating a one-off script</summary>

An agent writes a script to validate a dataset. The script runs once, but its inner loop checks 50,000 records.

```js
// The schema benchmark generates a mix of valid and invalid rows.
const between = (lo, hi) => x => x >= lo && x < hi
const rules = { age: between(18, 65), name: s => s.length > 1 }
const keys = Object.keys(rules)
let valid = 0
for (let i = 0; i < 50000; i++) {
  const row = { age: i % 100, name: i % 5 ? 'Ada' : '' }
  if (keys.every(k => rules[k](row[k]))) valid++
}
text(valid)
```

The [predicate fast path](src/array_loop.zig) checks the actual `every` method and callback instructions. If a check fails, ordinary JavaScript takes over.

**Why it matters.** Repetition within a single run can justify specialization. The [schema benchmark](bench/workloads.zig) counts 19,000 valid rows in [12 ms](#performance), including startup and compilation.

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
<summary>Example: replacing a worker during payment reconciliation</summary>

A script compares ledger entries with bank settlements. The worker saves the cell while it waits for a bank statement. A replacement worker must resume with the same balance, pending call and fuel.

```js
// Compare the ledger total with the bank's answer in cents.
const entries = await tools.ledger()
const balance = entries.reduce((sum, entry) => sum + entry.cents, 0)
const statement = await tools.statement()
text(balance - statement.cents)
```

The host can compare the snapshot bytes before it supplies the statement. It can also compare the final report and remaining fuel with an uninterrupted run.

**Why it matters.** A correct balance alone cannot reveal a reset budget. The host still owns external effects and must prevent duplicate payments independently of the snapshot.

</details>

## Comparison

### Execution and persistence

| Capability | [zembed](src/snapshot.zig) | [djs](https://github.com/earendil-works/djs/blob/21eda41a/ARCH.md) | [Ibex](https://github.com/expo/ibex/blob/d1f0cea/crates/ibex-vm/src/snapshot.rs) | [QuickJS-NG](https://github.com/quickjs-ng/quickjs/blob/a71d444b/quickjs.h) |
| :--- | :---: | :---: | :---: | :---: |
| Durable mid-loop snapshots | Yes | No | No | No |
| Mid-loop serialization | Yes | Yes¹ | No | No |
| In-memory preemption | Yes | Yes | Yes | No |
| Fuel budgets | Yes | Yes | Yes | No |
| Realm snapshots | Yes | Yes | Yes | No |
| Object graph serialization | Yes | Yes | Yes | Yes |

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
