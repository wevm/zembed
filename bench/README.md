# Benchmarks

zembed starts a cell in 1.6 ms, posts the fastest time on all seven CPU workloads, and thaws a paused cell in 6.2 ms, against djs, quickjs-ng, and ibex on one machine. ibex on JSON and djs on regular expressions sit within the noise of it, and quickjs-ng ships the smaller wasm module.

The table holds the median of three runs of `zig build cell-metrics` on a 4-core Intel Xeon at 2.60 GHz, on 2026-12-12 at zembed's first commit. Timings on that machine vary by 20% or more between runs, so treat rows within about 20% as a tie.

| Metric | zembed | djs | quickjs-ng | ibex |
| --- | --- | --- | --- | --- |
| Cell startup | 1.62 ms | 2.47 ms | 3.55 ms | 11.7 ms |
| Peak memory, empty cell | 2.2 MB | 5.2 MB | 3.8 MB | 11.7 MB |
| Warm cell | 0.163 ms | n/a | 0.819 ms | n/a |
| Nested call round trip | 0.061 ms | n/a | 0.070 ms | n/a |
| CPU, numeric loop | 41.8 ms | 299 ms | 342 ms | 71.5 ms |
| CPU, calls | 8.58 ms | 16.3 ms | 12.5 ms | 22.4 ms |
| CPU, JSON | 40.9 ms | 59.3 ms | 145 ms | 41.8 ms |
| CPU, regular expressions | 15.0 ms | 16.0 ms | 29.7 ms | 20.1 ms |
| CPU, strings | 22.4 ms | 40.3 ms | 30.5 ms | 38.8 ms |
| CPU, objects and Map | 276 ms | 621 ms | 508 ms | 436 ms |
| CPU, promises | 15.6 ms | 22.6 ms | 34.4 ms | 25.6 ms |
| Peak memory, 100,000 objects | 27.2 MB | 29.6 MB | 43.6 MB | 32.3 MB |
| Snapshot size | 296 kB | 603 kB | n/a | n/a |
| Thaw and finish | 6.23 ms | 46.5 ms | n/a | n/a |
| Cell wasm download, gzip -9 | 391 kB | n/a | 275 kB | n/a |

## What each row measures

`bench/cells.zig` runs every row as a fresh process, from spawn to exit, so startup counts in each. It drops a workload whose output differs from quickjs-ng's.

- **Cell startup and peak memory, empty cell.** A process that runs `text(1)`, and its peak resident set.
- **Warm cell.** A second `text(1)` in a process that already ran one. Only the two cell processes keep a process open, so djs and ibex have no row.
- **Nested call round trip.** 200 awaited host calls in a row, per call, over the `zembed-cell` protocol.
- **CPU rows.** Seven fixed workloads in `bench/cells.zig`: a numeric loop, function calls, JSON, regular expressions, strings, a Map of 100,000 objects that it sorts, and promises.
- **Peak memory, 100,000 objects.** The peak resident set of the objects workload.
- **Snapshot size and thaw.** A cell that holds 20,000 objects and waits on a call writes a snapshot, then a fresh process thaws it, settles the call, and finishes. `bench/cell_snap.zig` drives zembed, and `djs run --snapshot-after` and `djs resume` drive djs. quickjs-ng has no snapshots, and ibex snapshots a whole realm, not a cell paused on a call.
- **Cell wasm download.** `zembed-cell.wasm` and the same cell on quickjs-ng, both through `wasm-opt -Oz`, at gzip level 9.

## The engines

| Engine | Revision | Build | How a cell runs |
| --- | --- | --- | --- |
| zembed | this repository | ReleaseSafe, stripped | `zembed-cell` |
| quickjs-ng | `a71d444b`, vendored | ReleaseSafe, stripped | `qjs-cell`, the same cell process on quickjs-ng |
| djs | earendil-works/djs `21eda41a` | `cargo build --release` | `djs run FILE`, with a prelude that defines `text` |
| ibex | expo/ibex `d1f0cea` | `cargo build --release -p ibex-standalone --bin ibex` | `ibex run --bundler native FILE`, so its compile time counts |

## Run them

```sh
# zembed and quickjs-ng only
zig build cell-metrics
# All four engines, with djs and ibex built from their pinned revisions
zig build cell-metrics -Dcell-metrics-djs=/tmp/djs/target/release/djs -Dcell-metrics-ibex=/tmp/ibex/target/release/ibex
```

Uphill runs the same command 5 times in CI, scores each row against the best engine's value in `.agents/uphill/uphill.baseline.yaml`, and publishes the report that the README's badge reads. CI builds neither djs nor ibex, so their rows appear only in a run that names their binaries. `zig build budget` checks the byte sizes of `zembed-cell` and `zembed-cell.wasm` against `bench/budgets.zon` in every `verify`.
