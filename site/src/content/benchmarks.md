# Benchmarks

Each table compares one program with alternatives on the same workload. The tables report median CPU time in milliseconds. Compare within a column. The suites use different builds and hosts.

### JavaScript

The native JavaScript benchmark includes process startup and exit.

The `cell-start` case took 0.361 ms of CPU at the median. On `stream-pages`, Ibex used less than half the CPU of zembed.

|CPU (ms)|Start|JSON|Pages|
|---|---:|---:|---:|
|zembed|0.361|17.406|81.444|
|djs|1.418|34.177|107.790|
|Ibex|6.868|23.547|38.629|
|QuickJS|1.290|61.578|54.925|

Each number summarizes 12 runs on one pinned Linux x86-64 CPU. The runner measured user and system CPU for each child. These numbers describe native zembed at `780eaa2`. They do not measure the npm package, model latency or time spent waiting for a tool.

The full results also cover [resource use across sessions](https://github.com/wevm/zembed/blob/f602298/bench/soak.csv) and [peak memory](https://github.com/wevm/zembed/blob/f602298/bench/results.md).

### Private files

Node set up the workspace faster and used less peak memory at all three owner counts. Zembed used about a quarter of Node’s CPU for a literal search.

|CPU (ms)|Setup|Handle read|Search|Patch|
|---|---:|---:|---:|---:|
|zembed on Wasm|13.018|0.040|0.248|0.125|
|Node|1.532|0.028|0.994|1.323|

The [file driver](https://github.com/wevm/zembed/blob/7c616a0/bench/files-tools.md) ran 12 rounds. These times cover one operation with one owner. A patch changes two files and reverses the change.

### Shell

The [shell driver](https://github.com/wevm/zembed/blob/7c616a0/bench/shell/README.md) ran each script in a fresh process for 31 rounds after warmup. The pipeline prints two numbers and sorts them. The file script writes, appends and reads a file.

|CPU (ms)|Echo|Pipeline|File script|
|---|---:|---:|---:|
|zembed|0.287|0.436|0.391|
|psh|1.844|2.100|2.116|
|dash|0.662|1.640|1.313|
|bash|1.021|2.113|1.637|

Dash had the smallest executable at 129,736 bytes against 677,584 for zembed. Those sizes exclude external utilities.

### Python

The [Python driver](https://github.com/wevm/zembed/blob/7c616a0/bench/python/README.md) checked stdout and exit status across seven rounds. Each process runs the script once here, so startup accounts for much of the difference.

|CPU (ms)|Start|Loop|Standard input|
|---|---:|---:|---:|
|zembed|0.184|0.176|0.236|
|CPython|9.050|9.294|10.678|
|RustPython|19.993|20.460|23.859|

### Python libraries

The [library driver](https://github.com/wevm/zembed/blob/7c616a0/bench/pylib/README.md) measured five cold runs per workload. The native program led all three. On Node, the Wasm program took more CPU for JSON than both CPython and Nanocode.

|CPU (ms)|JSON|NumPy dot|pandas group|
|---|---:|---:|---:|
|zembed native|1.582|1.610|1.641|
|zembed on Node|90.804|82.937|86.465|
|CPython|25.226|86.258|326.296|
|Nanocode|74.071|310.401|999.779|

These inputs contain two integers, two products and three rows respectively. They measure short jobs. They do not predict throughput on large arrays or tables.

> **Reproduction**
>
> The [JavaScript method](https://github.com/wevm/zembed/blob/f602298/bench/METHOD.md) pins every engine and build. The [raw samples](https://github.com/wevm/zembed/blob/f602298/bench/samples.csv) include each round. Each other program links to its driver and samples.
