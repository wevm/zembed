# Reproduce the Code Mode results

Linux 6.1.190+ x86-64, Intel Xeon at 2.60 GHz, four virtual CPUs. `taskset` pinned the runner and every child to logical CPU 2. The runs used one engine at a time on 13 December 2026.

| Engine | Source | Build | Entry point |
| --- | --- | --- | --- |
| zembed | [4cc3a59](https://github.com/wevm/zembed/commit/4cc3a59f35991162b42110b81c9233561fbf4c30) | Zig 0.17.1 ReleaseSafe, stripped | `zembed-cell` |
| djs | [21eda41a](https://github.com/earendil-works/djs/commit/21eda41a0258f8a9501971e0ecf0936f5e5fecdc) | Rust 1.100.1 release | `djs run --body FILE` |
| QuickJS | [1febd3c](https://github.com/bellard/quickjs/commit/1febd3c32a91a246a452428b33020a4a5ebc2c21) | GCC 14.2.0, `make qjs` | `qjs -m FILE` |

## Run the suite

Run from the checkout with this report. The benchmark files extend the suite at `4cc3a59` without changes to the engine. For later revisions, run with `src` and `build.zig` from the measured commit.

```sh
# Build the two file engines in sibling directories.
git clone https://github.com/earendil-works/djs ../djs
git -C ../djs checkout 21eda41a0258f8a9501971e0ecf0936f5e5fecdc
cargo build --manifest-path ../djs/Cargo.toml --release --locked --bin djs
git clone https://github.com/bellard/quickjs ../quickjs
git -C ../quickjs checkout 1febd3c32a91a246a452428b33020a4a5ebc2c21
make -C ../quickjs qjs
DJS="$PWD/../djs/target/release/djs"
QJS="$PWD/../quickjs/qjs"

# Collect nine independent samples per row, then sample separate runs for the plots.
zig build -Doptimize=ReleaseSafe
ZEMBED_SAMPLES="$PWD/bench/samples.csv" taskset -c 2 zig build bench -- \
  --rounds 9 --djs "$DJS" --qjs "$QJS"
ZEMBED_SAMPLES="$PWD/bench/soak.csv" taskset -c 2 zig build bench -- --filter soak --rounds 9
zig build-exe bench/cells.zig -O ReleaseSafe -femit-bin=zig-out/bin/bench
taskset -c 2 python3 bench/trace.py "$DJS" "$QJS"

# Rebuild both plots and print the medians from the checked-in CSV files alone.
uv run --with matplotlib==3.11.2 python bench/plot.py > bench/results.md
```

## Compare like with like

The [runner](cells.zig) rotates the first engine each round. Each script starts a fresh process. The file CLIs map `text` to `console.log(String(v))`. File creation precedes timing. zembed reads the same script through its JSON protocol. These numbers include the CLI and its transport.

The runner rejects a failed process or a result that differs from the expected text after it trims file output. The [extra cases](workloads.zig) include [a four-batch window](batches.js), [64 buffers](pages.js) and 1,000 searches through a log line. Each buffer writes and reads one byte per 4 KiB page.

The [session driver](sessions.zig) keeps one process per sample. It checks every wait, tool input, output, store and yield flag. The host returns echoes in order for sequential calls and in reverse for parallel calls. Journal replay feeds the first cell's answers to the second.

## Read the data

- [Samples](samples.csv) and [long sessions](soak.csv): child user plus system CPU and peak RSS from `rusage`, including startup and exit. Script wall time runs from spawn to exit. Empty wall fields mean the session driver measures CPU and RSS only.
- [Traces](trace.csv): one extra checked run per line. The [observer](trace.py) reads `/proc/PID/smaps_rollup` for current RSS and `/proc/PID/stat` for cumulative CPU in 10 ms ticks. RSS includes shared pages and the allocator.
- [Charts](plot.py): monotonic time starts at the first observation of each executable. Polls pause 1 ms for scripts and 5 ms for sessions. Samples can miss short peaks. The observer shares CPU 2, so the tables exclude these runs. Dots mark the last sample before exit.

## Compare heap limits

The [sweep](heaps.md) measures zembed `4cc3a59`, before the engine refactor at `8792526`. Each round rotates the first limit by one position. Eight rounds put each limit first once for every workload. The sweep includes the 13 standard sessions and all three long sessions.

```sh
# Run 45 workloads at eight limits, then rebuild the tables from the CSV.
ZEMBED_HEAPS="$PWD/bench/heaps.csv" taskset -c 2 zig build bench -- --rounds 8
python3 bench/heaps.py > bench/heaps.md
```

`--memory-bytes` limits the JavaScript heap, not the process. RSS also counts code and host buffers. The runner records OOM only for an explicit out-of-memory reply from a script and a clean exit. Wrong answers, session failures and crashes stop the sweep.

## Other measurements

```sh
# Filter by name, add Ibex or compare the thirteen sessions with the CI reference.
zig build bench -- --filter memory --rounds 5
zig build bench -- --ibex ibex --djs djs --qjs qjs --rounds 8
git worktree add --detach ../reference 70127847dfbd54e400569898edb430450827efd6
(cd ../reference && zig build -Doptimize=ReleaseSafe)
zig build bench -- --session-baseline ../reference/zig-out/bin/zembed-cell --rounds 12

# Measure fleet PSS, lifecycle costs, snapshot thaw and compressed Wasm size.
zig build cell-memory -Dcells=10000
zig build cell-metrics
```

CI alternates builds for 12 pairs. A median regression must exceed both 20% and an absolute threshold of 0.25 ms CPU or 0.5 MiB RSS. `--session-baseline` requires at least nine rounds.
