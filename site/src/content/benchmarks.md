# Benchmarks

These benchmarks compare the native JavaScript program with other engines. They measure the cost of running scripts, including process startup and exit. They do not measure the entire sandbox or an agent task.

The `cell-start` case took 0.361 ms of CPU at the median. On `stream-pages`, Ibex used less than half the CPU of zembed.

|CPU (ms)|Start|JSON|Pages|
|---|---:|---:|---:|
|zembed|0.361|17.406|81.444|
|djs|1.418|34.177|107.790|
|Ibex|6.868|23.547|38.629|
|QuickJS|1.290|61.578|54.925|

Each number summarizes 12 runs on one pinned Linux x86-64 CPU. The runner measured user and system CPU for each child. These numbers describe native zembed at `780eaa2`. They do not measure the npm package, model latency or time spent waiting for a tool.

The full results also cover [resource use across sessions](https://github.com/wevm/zembed/blob/f602298/bench/soak.csv) and [peak memory](https://github.com/wevm/zembed/blob/f602298/bench/results.md).

> **Reproduction**
>
> The [method](https://github.com/wevm/zembed/blob/f602298/bench/METHOD.md) pins every engine and build. The [raw samples](https://github.com/wevm/zembed/blob/f602298/bench/samples.csv) include each round.
