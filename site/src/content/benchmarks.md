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

### Forks

The [publication driver](https://github.com/wevm/zembed/blob/dac6b80/bench/forks/README.md) replaces a 4 KiB file, checks the review and publishes it. Each value covers one warm publication over 21 paired rounds. Both implementations keep the file in memory.

|CPU (ms)|1 session|10 sessions|50 sessions|
|---|---:|---:|---:|
|zembed|0.009493|0.007372|0.007377|
|SQLite|0.025031|0.010018|0.011331|

### Mounts

The [mount driver](https://github.com/wevm/zembed/blob/dac6b80/bench/mounts/nanocode/README.md) compares two routes to the same Nanocode store. Only the mounted route syncs receipts. These times include that extra work for each 4 KiB operation across 50 owners.

|CPU (ms)|Read|Warm replacement|
|---|---:|---:|
|Mounted|0.68155|0.71623|
|Direct Nanocode|0.00030|0.00546|

### Shell

The [shell driver](https://github.com/wevm/zembed/blob/7c616a0/bench/shell/README.md) ran each script in a fresh process for 31 rounds after warmup. The pipeline prints two numbers and sorts them. The file script writes, appends and reads a file.

|CPU (ms)|Echo|Pipeline|File script|
|---|---:|---:|---:|
|zembed|0.287|0.436|0.391|
|psh|1.844|2.100|2.116|
|dash|0.662|1.640|1.313|
|bash|1.021|2.113|1.637|

Dash had the smallest executable at 129,736 bytes against 677,584 for zembed. Those sizes exclude external utilities.

### Standalone utilities

Each utility ran in a fresh process for 12 rounds. Zembed used less CPU than the corresponding host command on all 87 direct jobs. BusyBox beat zembed on CPU for 48 of 66 shared commands and on peak memory for 65.

|CPU (ms)|cat|sort|sed|sha256sum|
|---|---:|---:|---:|---:|
|zembed|0.3245|0.3545|0.3770|0.3290|
|Host command|0.6130|0.7215|0.9370|1.4950|
|BusyBox|0.1540|0.7475|0.5520|0.1970|

The [utility tables](https://github.com/wevm/zembed/blob/53a3aca/bench/utils/results.md) report each command separately. The measurements include startup and exclude fixture setup.

### Pipes

The [pipeline benchmark](https://github.com/wevm/zembed/blob/3a85229/bench/jobs/README.md) copies the same bytes through `cat | cat` over 30 rounds. Zembed runs both stages in one job from a fixed plan. The shells also parse the command. BusyBox used less peak memory at every size.

|CPU (ms)|1 byte|4 KiB|64 KiB|
|---|---:|---:|---:|
|zembed|0.2310|0.2405|0.2810|
|dash and GNU cat|1.8685|1.8590|1.9465|
|BusyBox|0.4345|0.4185|0.4540|

### Recovery

The [recovery benchmark](https://github.com/wevm/zembed/blob/3a85229/bench/recovery/README.md) resumes a two-stage pipeline after a clean restart. All three implementations commit to SQLite 23 times per machine on resume. These medians cover the job loop over 12 rounds, excluding startup.

|CPU (ms)|1 machine|10 machines|50 machines|
|---|---:|---:|---:|
|zembed native|6.548|46.990|187.375|
|zembed on Wasm|10.427|57.101|199.177|
|Node and SQLite|8.041|57.472|145.965|

### Network programs

The [network driver](https://github.com/wevm/zembed/blob/67f0b07/bench/network/README.md) checks each response against a local HTTP server. These 24 cold rounds include Node startup, two Wasm modules and a fresh SQLite journal for the SDK. Native commands skip the journal and policy checks.

|CPU (ms)|curl GET|wget GET|curl POST|Git heads|
|---|---:|---:|---:|---:|
|zembed on Node|86.296|85.899|95.382|86.885|
|Native command|6.680|2.713|6.412|9.104|

The [Zig SDK run](https://github.com/wevm/zembed/blob/4288c4c/bench/network/native.md) kept the SQLite journal and repeated all 24 rounds with fresh command measurements. Zig spent less CPU on POST and Git heads. The installed commands still finished sooner in every case.

|CPU (ms)|curl GET|wget GET|curl POST|Git heads|
|---|---:|---:|---:|---:|
|zembed on Zig|4.209|4.172|4.908|3.634|
|Native command|5.843|2.473|5.920|8.348|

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
