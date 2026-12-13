# Reproduce the Code Mode results

Linux 6.1.190+ x86-64, Intel Xeon at 2.60 GHz, four virtual CPUs. `taskset` pinned the runner and every child to logical CPU 2. The runs used one engine at a time on 13 December 2026.

| Engine | Source | Build | Entry point |
| --- | --- | --- | --- |
| zembed | [780eaa2](https://github.com/wevm/zembed/commit/780eaa2a564fd53446de1baad5d7c5fd218cf505) | Zig 0.17.1 ReleaseSafe, stripped | `zembed-cell` |
| djs | [21eda41a](https://github.com/earendil-works/djs/commit/21eda41a0258f8a9501971e0ecf0936f5e5fecdc) | Rust 1.100.1 release | `djs run --body FILE` |
| Ibex | [97a44c3](https://github.com/expo/ibex/commit/97a44c31605b5dae1cf242d926b9dfde4b27aa4d) | Rust 1.100.1 release | `ibex run --bundler native FILE` |
| QuickJS | [1febd3c](https://github.com/bellard/quickjs/commit/1febd3c32a91a246a452428b33020a4a5ebc2c21) | GCC 14.2.0, `make qjs` | `qjs -m FILE` |

## Run the suite

For the measured engine and runner, use [the report checkout](https://github.com/wevm/zembed/tree/d157e7f069fc59fa60acdcaa03f4922ea014269a). Its engine matches `780eaa2`. The four engines run JavaScript. A separate Wasm probe compares the two compiler modes.

```sh
# Build the three file engines in sibling directories.
git clone https://github.com/earendil-works/djs ../djs
git -C ../djs checkout 21eda41a0258f8a9501971e0ecf0936f5e5fecdc
cargo build --manifest-path ../djs/Cargo.toml --release --locked --bin djs
git clone https://github.com/expo/ibex ../ibex
git -C ../ibex checkout 97a44c31605b5dae1cf242d926b9dfde4b27aa4d
cargo build --manifest-path ../ibex/Cargo.toml --release --locked -p ibex-standalone --bin ibex
git clone https://github.com/bellard/quickjs ../quickjs
git -C ../quickjs checkout 1febd3c32a91a246a452428b33020a4a5ebc2c21
make -C ../quickjs qjs
DJS="$PWD/../djs/target/release/djs"
IBEX="$PWD/../ibex/target/release/ibex"
QJS="$PWD/../quickjs/qjs"

# Collect twelve independent samples per row without probes.
zig build -Doptimize=ReleaseSafe
ZEMBED_SAMPLES="$PWD/bench/samples.csv" taskset -c 2 zig build bench -- \
  --rounds 12 --djs "$DJS" --ibex "$IBEX" --qjs "$QJS"
ZEMBED_SAMPLES="$PWD/bench/soak.csv" taskset -c 2 zig build bench -- --filter soak --rounds 12

# Rebuild the charts and print the medians from the checked-in CSV files alone.
uv run --with matplotlib==3.11.2 python bench/plot.py > bench/results.md
```

On current main, `zig build bench -- --format markdown --rounds 16 --djs "$DJS" --ibex "$IBEX" --qjs "$QJS"` prints the root README tables with ratios from one run.

## Compare like with like

The [runner](cells.zig) rotates the first engine each round. Each script starts a fresh process. The file CLIs map `text` to `console.log(String(v))`. File creation precedes timing. zembed reads the same script through its JSON protocol. These numbers include the CLI and its transport.

The runner rejects a failed process or a result that differs from the expected text after it trims file output. The [extra cases](workloads.zig) include [a four-batch window](batches.js), [64 buffers](pages.js) and 1,000 searches through a log line. Each buffer writes and reads one byte per 4 KiB page.

The [session driver](sessions.zig) keeps one process per sample. It checks every wait, tool input, output, store and yield flag. The host returns echoes in order for sequential calls and in reverse for parallel calls. Journal replay feeds the first cell's answers to the second.

## Read the data

- [Samples](samples.csv) and [long sessions](soak.csv): child user plus system CPU and peak RSS from `rusage`, including startup and exit. Script wall time runs from spawn to exit. Empty wall fields mean the session driver measures CPU and RSS only.
- [Traces](trace.csv): one run per engine and workload. The [observer](trace.py) reads `/proc/PID/smaps_rollup` for current RSS and `/proc/PID/stat` for cumulative CPU in 10 ms ticks. RSS includes shared pages and the allocator.
- [Time series](plot.py): elapsed seconds since the host released the start barrier. The observer targets 5 ms between active samples and 10 ms during idle. Samples can miss short peaks. Event times mark receipt on a pipe, not pause durations.
- [Script distributions](results.md): each engine ranks its own 29 medians from lowest to highest. Equal ranks can represent different scripts. The scale charts compare the same scripts at each workload size. Snapshot charts use run number, not elapsed time, on the horizontal axis.

## Reproduce the memory traces

Use separate worktrees for the [probes](probes/). They report natural collections without forcing one. The timing tables exclude these builds. The observer runs on CPU 1 and launches each workload on CPU 2.

```sh
# Start with the pinned checkouts above and an empty directory.
set -e
T=$(mktemp -d)
git worktree add --detach "$T/zembed" 780eaa2
git -C ../djs worktree add --detach "$T/djs" 21eda41a
git -C ../ibex worktree add --detach "$T/ibex" 97a44c3
git -C ../quickjs worktree add --detach "$T/qjs" 1febd3c
for engine in zembed djs ibex qjs; do
  git -C "$T/$engine" apply "$PWD/bench/probes/$engine.patch"
done
cp -R bench "$T/runner"
patch -d "$T/runner" -p1 < bench/probes/runner.patch

# Build the probes and record the traces separately from the median runs.
(cd "$T/zembed" && zig build -Doptimize=ReleaseSafe)
zig build-exe "$T/runner/cells.zig" -O ReleaseSafe -femit-bin="$T/bench"
cargo build --manifest-path "$T/djs/Cargo.toml" --release --locked --bin djs
cargo build --manifest-path "$T/ibex/Cargo.toml" --release --locked -p ibex-standalone --bin ibex
make -C "$T/qjs" qjs
taskset -c 1 python3 bench/trace.py "$T"
uv run --with matplotlib==3.11.2 python bench/plot.py > bench/results.md
```

Each engine checks `2069422400:156:item4999` on each of 64 object runs and `2484192` on each of 144 buffer runs. The host checks the count. Each run returns from the workload function before the final barrier, with no retained array in the caller.

The file engines block inside their final print. zembed waits on a host call. For sessions, the driver holds stdin open after the last checked reply. After one second of idle samples, the observer releases the barrier and checks exit without recording teardown.

Time series plot median RSS or cumulative CPU against median sample time. Object rotation uses 50 ms windows to show short cycles. Buffer rotation and extended sessions use 200 ms windows. Active and idle samples occupy separate bins. The idle table takes the median over all idle samples in one trace. The CSV retains the individual samples and collection events.

| Probe | `post_gc_bytes` after each collection | `arena_bytes` |
| --- | --- | --- |
| zembed | Live heap after compaction, including the pinned prefix | Heap commit frontier at each commit and collection |
| djs | Arena occupancy after minor or full GC | Arena capacity at collection, not committed pages |
| Ibex | Realm charge after minor or major GC, including external buffers and auxiliary tables | No comparable counter |
| QuickJS | Runtime allocator charge after cycle collection | No comparable counter |

Only RSS has the same definition across engines. Minor collections can leave unreachable old objects. QuickJS also frees objects by reference count without a cycle event. Blank fields mean no measurement, not zero.

The zembed frontier includes a 1 MiB demand-paged allowance above the realm. Further growth requests `MADV_POPULATE_WRITE` in chunks. This counter tracks the engine's commit policy, not physical residency. The chart never treats a configured limit as committed memory.

## Compare heap limits

The [sweep](heaps.md) measures zembed `780eaa2`. Eight rounds put each limit first once for every workload. The sweep includes all 29 scripts, 13 standard sessions and three long sessions. The separate snapshot helper has no heap flag.

```sh
# Run 45 workloads at eight limits, then rebuild the tables from the CSV.
ZEMBED_HEAPS="$PWD/bench/heaps.csv" taskset -c 2 zig build bench -- --rounds 8
python3 bench/heaps.py > bench/heaps.md
```

`--memory-bytes` limits the JavaScript heap, not the process. RSS also counts code and host buffers. The runner records OOM only for an explicit out-of-memory reply from a script and a clean exit. Wrong answers, session failures and crashes stop the sweep.

## Other measurements

```sh
# Filter by name or compare the thirteen sessions with the CI reference.
zig build bench -- --filter memory --rounds 5
git worktree add --detach ../reference 70127847dfbd54e400569898edb430450827efd6
(cd ../reference && zig build -Doptimize=ReleaseSafe)
zig build bench -- --session-baseline ../reference/zig-out/bin/zembed-cell --rounds 12

# Measure lifecycle costs, compressed Wasm size, fleet memory and compiler time.
taskset -c 2 zig build cell-metrics -Dcell-metrics-djs="$DJS" -Dcell-metrics-ibex="$IBEX"
for n in 1 100 1000 10000; do taskset -c 2 zig build cell-memory -Dcells=$n; done
zig build wasm
taskset -c 2 node --no-warnings tests/migration/fleet.mjs zig-out/bin/zembed-cell.wasm 512
taskset -c 2 zig build type-latency
```

The [output](measurements.txt) starts with the 12-round benchmark, then the single-run Uphill metrics, native fleets, Node fleet and compiler probe. Snapshot writes include startup and object creation. Each round writes a fresh image and verifies the resumed output. Size refers to the last image.

Each native fleet uses 64 MiB heap limits. Node 26.13.1 runs two fleets with 1 MiB limits in one Wasm instance. The [compiler probe](compilation.mjs) alternates modes, discards seven warm-up pairs and reports the median of 25 ratios of 40-run medians.

CI alternates builds for 12 pairs. A median regression must exceed both 20% and an absolute threshold of 0.25 ms CPU or 0.5 MiB RSS. `--session-baseline` requires at least nine rounds.
