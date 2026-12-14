# Benchmarks

The JavaScript and [private file](#files) benchmarks measure different work. The first includes process startup and exit. The second measures individual calls on an open machine. Neither measures an agent task.

**JavaScript.** The `cell-start` case took 0.361 ms of CPU at the median. On `stream-pages`, Ibex used less than half the CPU of zembed.

|CPU (ms)|Start|JSON|Pages|
|---|---:|---:|---:|
|zembed|0.361|17.406|81.444|
|djs|1.418|34.177|107.790|
|Ibex|6.868|23.547|38.629|
|QuickJS|1.290|61.578|54.925|

Each number summarizes 12 runs on one pinned Linux x86-64 CPU. The runner measured user and system CPU for each child. These numbers describe native zembed at `780eaa2`. They do not measure the npm package, model latency or time spent waiting for a tool.

The full results also cover [resource use across sessions](https://github.com/wevm/zembed/blob/c36c110/bench/soak.csv) and [peak memory](https://github.com/wevm/zembed/blob/c36c110/bench/results.md).

**Private files.** One writer alternated contents at `/work/log` on a pinned Linux x86-64 core at `6161d51`. These warm replacement medians exclude startup, disk I/O and durable commits. Compare implementations within each host in the [filesystem report](https://github.com/wevm/zembed/blob/c36c110/bench/README.md#private-filesystem).

|Host|Replace 64 KiB|Replace 8 MiB|
|---|---:|---:|
|Zig|1.440 µs|553 µs|
|Rust|1.559 µs|619 µs|
|TypeScript on Node.js 26.13.1|3.04 µs|686 µs|
|TypeScript on Bun 1.4.4|5.43 µs|899 µs|

The native runs alternate a buffer and its reverse. The Wasm runs alternate ASCII lines and binary data and await each write. For a different workload, `zig build bench-files -Doptimize=ReleaseSafe` measures warm reads and edits through Zig.

> **Reproduction**
>
> The [method](https://github.com/wevm/zembed/blob/c36c110/bench/METHOD.md) pins every engine and build. The [raw samples](https://github.com/wevm/zembed/blob/c36c110/bench/samples.csv) include each round.
