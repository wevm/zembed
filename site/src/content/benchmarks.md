# Benchmarks

The benchmarks time the JavaScript tool against other engines on the same scripts. They include process startup and exit. They do not measure a whole agent task, model latency or time spent in a tool.

The `cell-start` case took 0.361 ms of CPU at the median. On `stream-pages`, Ibex used less than half the CPU of Zembed.

|CPU (ms)|Start|JSON|Pages|
|---|---:|---:|---:|
|Zembed|0.361|17.406|81.444|
|djs|1.418|34.177|107.790|
|Ibex|6.868|23.547|38.629|
|QuickJS|1.290|61.578|54.925|

Each number summarizes 12 runs on one pinned Linux x86-64 CPU. The runner measured user and system CPU for each child. The numbers describe native Zembed at `780eaa2`, not the npm package.

```sh
# Run the cell metrics from the repository root, with djs and Ibex checkouts.
zig build cell-metrics -Dcell-metrics-djs=PATH -Dcell-metrics-ibex=PATH
```

The full results also cover [resource use across sessions](https://github.com/wevm/zembed/blob/f602298/bench/soak.csv) and [peak memory](https://github.com/wevm/zembed/blob/f602298/bench/results.md). [Compared to alternatives](#comparison) adds filesystem and snapshot rows.

> **Reproduction**
>
> The [method](https://github.com/wevm/zembed/blob/f602298/bench/METHOD.md) pins every engine and build. The [raw samples](https://github.com/wevm/zembed/blob/f602298/bench/samples.csv) include each round.
