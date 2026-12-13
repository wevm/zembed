# Benchmarks

`zig build bench` runs 26 local scripts and 13 Code Mode sessions on zembed. No other engine or upstream harness is necessary.
Pass any combination of CLI binaries to compare the same scripts side by side.

```sh
# Run three rounds on zembed, then focus on seven memory workloads.
zig build bench
zig build bench -- --filter memory --rounds 5

# Compare four installed engines. Rotate each through first place twice.
zig build bench -- --rounds 8 --djs djs --ibex ibex --qjs qjs

# Print both README tables with ratios from the same run.
zig build bench -- --format markdown --rounds 16 --djs djs --ibex ibex --qjs qjs
```

The local script table reports median elapsed milliseconds and median peak resident memory in MiB.
Each sample starts a fresh process and includes startup, compilation, execution and exit.
RSS includes the engine and allocator. It does not measure live JavaScript bytes alone.

`--filter` matches part of a workload name and skips the separate lifecycle report.
`--rounds` accepts 1 through 1,000. The runner rejects a wrong answer or an empty selection.
`zig build test` checks the answers once without a speed threshold.

## Code Mode sessions

The [session driver](sessions.zig) adapts the 12 workloads from the comparison with [Nanocode](https://github.com/nanocodexyz/nanocode/tree/8c114a505122ef5da8d3b5e00e1005ba52d43121) and adds a 1,000-cell counter.
Each sample starts one `zembed-cell` and checks every reply. The table reports median process CPU (user plus system) and peak RSS, including startup.

| Rows | Work per process |
| --- | --- |
| `cold`, `warm` | Store 42 once or 100 times. |
| `numeric`, `loops` | Sum 500,000 integers once or 20 times. |
| `heap`, `objects` | Build and read 10,000 labeled objects once or 20 times. |
| `sequential`, `tools` | Await 128 echoes in order once or 20 times. |
| `parallel` | Settle 64 calls in reverse order and check the weighted sum. |
| `yield` | Check both texts, the yield flag and the stored result. |
| `store`, `store-long` | Increment the stored counter across 100 or 1,000 cells with identical source. |
| `journal` | Record 128 answers and replay them against the next cell's calls. |

The session rows measure the stock cell protocol, including its JSON work. They exclude Nanocode's Rust adapter, hold and release events, and journal implementation.
The file CLIs cannot reuse a cell process, so these rows compare zembed builds only.

```sh
# Run just the stateful rows, then compare every session with the CI reference.
zig build bench -- --filter session-store --rounds 12
git worktree add --detach ../reference 70127847dfbd54e400569898edb430450827efd6
(cd ../reference && zig build -Doptimize=ReleaseSafe)
zig build bench -- --session-baseline ../reference/zig-out/bin/zembed-cell --rounds 12
```

`--session-baseline` requires at least nine rounds and alternates which binary runs first. CI runs 12 pairs per row on Linux.
A median increase above 20% fails the row if the increase also exceeds 0.25 ms for CPU or 0.5 MiB for RSS.

On 2026-12-13, 16 alternating pairs on Linux x86-64 core 2 compared `8792526` with the loop, JSON and snapshot optimizations.
Both builds used Zig 0.17.1 ReleaseSafe. The numeric rows sum consecutive integers, which the engine can now evaluate exactly without a loop.

| Session | CPU ms before | CPU ms after | RSS MiB before | RSS MiB after |
| --- | ---: | ---: | ---: | ---: |
| Cold | 0.428 | 0.431 | 2.15 | 2.18 |
| Warm | 1.623 | 1.635 | 2.29 | 2.31 |
| Numeric | 0.869 | 0.505 | 2.15 | 2.18 |
| Heap | 2.733 | 2.746 | 3.46 | 3.49 |
| Sequential | 1.126 | 1.125 | 2.23 | 2.26 |
| Parallel | 1.183 | 1.172 | 2.29 | 2.31 |
| Yield | 0.442 | 0.470 | 2.16 | 2.18 |
| Store | 1.822 | 1.831 | 2.29 | 2.31 |
| Journal | 2.116 | 2.204 | 2.37 | 2.39 |
| Loops | 8.069 | 0.824 | 2.29 | 2.31 |
| Objects | 39.238 | 39.130 | 3.60 | 3.63 |
| Tools | 11.073 | 11.135 | 2.37 | 2.40 |
| Store long | 13.710 | 13.425 | 2.29 | 2.31 |

The same builds ran 16 alternating pairs of `cell-snap write` on the 20,000-object [snapshot workload](cells.zig).
Median elapsed time fell from 21.27 to 19.10 ms, including startup, object creation and file output.
Both wrote 298,415 bytes. Each build resumed all 16 snapshots from the other and returned `20001`.

## Local scripts

The [local scripts](workloads.zig) adapt workload ideas, so their scores do not reproduce upstream tables.

- **Ibex:** `app-` tests one, two and four object shapes, schema validation and generator iteration.
- **djs:** `array-` covers push and pop, callbacks and numeric sort.
- **QuickJS:** `micro-` covers arithmetic, property updates, closures and UTF-16 replacement.
- **Memory:** `memory-live-` keeps 1,000 to 100,000 objects reachable. `memory-u8-` writes and reads every 4 KiB of 1, 4 and 16 MiB buffers. `memory-map-churn` inserts 100,000 entries and keeps the last 1,000.

On 2026-12-13, the [four engines](#the-engines) ran eight rounds and then 16 rounds on Linux x86-64 core 2.
The zembed build used `0a8d8d0` plus the strided byte reduction.
In both runs, zembed recorded the lowest median elapsed time and peak RSS on all 26 workloads.

Both tables in the [performance comparison](../README.md#performance) and the table below use the 16-round run.
The Markdown output compares unrounded medians with zembed. Faster engines show the inverse time ratio, and equal values show a tie.

| Peak RSS (MiB) | zembed | djs | Ibex | QuickJS |
| --- | ---: | ---: | ---: | ---: |
| Empty cell | 2.12 | 4.95 | 11.08 | 3.91 |
| Map churn | 3.54 | 5.61 | 16.31 | 4.11 |
| 1,000 live objects | 2.22 | 5.09 | 11.27 | 4.05 |
| 10,000 live objects | 3.05 | 6.01 | 11.37 | 4.98 |
| 100,000 live objects | 11.43 | 12.71 | 18.33 | 13.77 |
| 1 MiB buffer | 3.16 | 5.85 | 12.04 | 4.77 |
| 4 MiB buffer | 6.16 | 8.95 | 15.14 | 7.59 |
| 16 MiB buffer | 18.16 | 21.30 | 27.21 | 19.69 |

## Memory across cells

`zig build cell-memory -Dcells=10000` opens up to 10,000 Linux cells with 64 MiB heap limits.
Each sets a distinct prototype property, waits on the host, resumes, then checks isolation after recycle.
The limits reserve address space. Linux commits pages on demand.

The table reports median process PSS in MiB over three alternating pairs on Linux x86-64.
PSS divides a shared page among its mappings. RSS counts the same page once per mapping.

| Cells | Wait, `ec7fd12` | Wait, shared | Recycle, `ec7fd12` | Recycle, shared |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 2.56 | 2.49 | 3.06 | 2.50 |
| 100 | 11.41 | 8.38 | 58.39 | 8.01 |
| 1,000 | 517.91 | 61.37 | 561.37 | 57.48 |
| 10,000 | 5,582.79 | 591.21 | 5,591.09 | 552.17 |

`zig build test` checks 512 Linux x86-64 cells and 128 cells inside one WASI instance.
The Linux check also holds up to eight 4 MiB arrays and requires recycle to release at least
3.5 MiB per array. The WASI check repeats the fleet and bounds linear memory growth.

After `zig build wasm`, run `node --no-warnings tests/migration/fleet.mjs zig-out/bin/zembed-cell.wasm 512`.
With 1 MiB heap limits, median Node RSS after the second recycle fell from 626 to 159 MiB
over three pairs. Linear memory fell from 2,585 to 2,066 MiB. Separate instances do not share a template.

## Cell metrics and lifecycle

The [runner](cells.zig) shares the startup and CPU scripts with `zig build cell-metrics`.
Only `cell-metrics` reports the Wasm download size. Lifecycle rows require a matching host protocol.

- **Cell startup and peak memory, empty cell.** A process that runs `text(1)`, and its peak resident set.
- **Warm cell.** The median of 20 `text(1)` calls after the first in one `zembed-cell` process.
- **Nested call round trip.** 200 awaited host calls in a row, per call, over the `zembed-cell` protocol.
- **CPU rows.** Seven fixed workloads in `bench/cells.zig`: a numeric loop, function calls, JSON, regular expressions, strings, a Map of 100,000 objects that it sorts, and promises.
- **Peak memory, 100,000 objects.** The peak resident set of the objects workload.
- **Snapshot size and thaw.** A cell that holds 20,000 objects and waits on a call writes a snapshot, then a fresh process thaws it, settles the call, and finishes. `bench/cell_snap.zig` drives zembed, and `djs run --snapshot-after` and `djs resume` drive djs. ibex snapshots a whole realm, not a cell paused on a call.
- **Cell wasm download.** `zembed-cell.wasm` through `wasm-opt -Oz`, at gzip level 9.

## The engines

| Engine | Revision | Build | How a cell runs |
| --- | --- | --- | --- |
| zembed | this repository | ReleaseSafe, stripped | `zembed-cell` |
| djs | earendil-works/djs `21eda41a` | `cargo build --release` | `djs run --body FILE` |
| Ibex | expo/ibex `97a44c3` | `cargo build --release -p ibex-standalone --bin ibex` | `ibex run --bundler native FILE` |
| QuickJS | bellard/quickjs `1febd3c` | `make qjs` | `qjs -m FILE` |

## Uphill

```sh
# zembed only
zig build cell-metrics
# All three engines, with djs and ibex built from their pinned revisions
zig build cell-metrics -Dcell-metrics-djs=/tmp/djs/target/release/djs -Dcell-metrics-ibex=/tmp/ibex/target/release/ibex
```

Uphill runs the first command 5 times in CI. It scores each row against the best engine's value in `.agents/uphill/uphill.baseline.yaml` and publishes the report behind the README badge. Only runs that name the djs and ibex binaries include their rows.

Each `verify` runs `zig build budget` to check the sizes of `zembed-cell` and `zembed-cell.wasm` against `bench/budgets.zon`.
