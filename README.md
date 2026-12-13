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

### Frame-relative register windows

Each function call has a **frame**. Its registers are numbered slots for arguments, locals and temporary values. The [interpreter](src/run.zig) counts from the frame's base, so register 0 can hold a different value in each call.

The [compiler](src/registers.zig) records where each instruction's window ends relative to that base. For an ordinary function call, the first argument already sits where the callee's window starts.

When `remaining(500, 30)` calls `cost(30)`, both frames use the same stack. At 8 cents per minute, `cost` returns 240 cents. Each frame counts register 0 from its own base:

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
