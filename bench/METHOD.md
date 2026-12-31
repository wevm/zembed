# Reproduce the benchmarks

Linux 6.1.190+ x86-64, Intel Xeon at 2.60 GHz, four virtual CPUs. `taskset` pinned the runner and every child to logical CPU 2. The JavaScript, file system and Python runs used one engine at a time on 23 December 2026, with nothing else running.

| Engine | Source | Build | Entry point |
| --- | --- | --- | --- |
| zembed | [e75ca42](https://github.com/wevm/zembed/commit/e75ca422ca210c3142257baaadc0e485abf5715e) | Zig 0.17.1 ReleaseSafe, stripped | `zembed-cell` |
| djs | [21eda41a](https://github.com/earendil-works/djs/commit/21eda41a0258f8a9501971e0ecf0936f5e5fecdc) | Rust 1.100.1 release | `djs run --body FILE` |
| Ibex | [97a44c3](https://github.com/expo/ibex/commit/97a44c31605b5dae1cf242d926b9dfde4b27aa4d) | Rust 1.100.1 release | `ibex run --bundler native FILE` |
| QuickJS | [1febd3c](https://github.com/bellard/quickjs/commit/1febd3c32a91a246a452428b33020a4a5ebc2c21) | GCC 14.2.0, `make qjs` | `qjs -m FILE` |

## Run the suite

Run the suite from this checkout. The four engines run JavaScript. A separate Wasm probe compares the two compiler modes.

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
BIN=/tmp/zembed-programs
bench/programs.sh "$BIN" cells
taskset -c 2 "$BIN/bench" cells --zembed "$BIN/zembed-cell" --snap "$BIN/cell-snap" \
  --rounds 12 --samples bench/samples.csv --djs "$DJS" --ibex "$IBEX" --qjs "$QJS"

# Rebuild the charts and print the medians from the checked-in CSV files alone.
uv run --with matplotlib==3.11.2 python bench/plot.py > bench/results.md
python3 bench/summary.py javascript
```

On current main, `bench cells --markdown yes --rounds 16` with the same engines prints the root README tables with ratios from one run.

## Compare like with like

The [runner](../src/apps/bench/rows.blood) rotates the first engine each round. Each script starts a fresh process. The file CLIs map `text` to `console.log(String(v))`. File creation precedes timing. zembed reads the same script through its JSON protocol. These numbers include the CLI and its transport.

The runner rejects a failed process or a result that differs from the expected text after it trims file output. The [cases](workloads.txt) include [a four-batch window](batches.js), [64 buffers](pages.js) and 1,000 searches through a log line. Each buffer writes and reads one byte per 4 KiB page.

The [session driver](../src/apps/bench/sessions.blood) keeps one process per sample. It checks every wait, tool input, output, store and yield flag. The host returns echoes in order for sequential calls and in reverse for parallel calls. Journal replay feeds the first cell's answers to the second.

## Read the data

- [Samples](samples.csv) and [long sessions](soak.csv): child user plus system CPU and peak RSS from `rusage`, including startup and exit. Wall time runs from spawn to exit. Older samples omit session wall time.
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
mkdir "$T/runner"
git archive v0.46.1 bench | tar -x --strip-components=1 -C "$T/runner"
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
taskset -c 2 "$BIN/bench" heaps bench/heaps.csv --zembed "$BIN/zembed-cell" --rounds 8
python3 bench/heaps.py > bench/heaps.md
```

`--memory-bytes` limits the JavaScript heap, not the process. RSS also counts code and host buffers. The runner records OOM only for an explicit out-of-memory reply from a script and a clean exit. Wrong answers, session failures and crashes stop the sweep.

## Measure private files

Compare path operations on one warm `/work/log` with one writer. The [results and raw samples](../specs/core/003-files/research/evidence/native-storage.md)
separate caller buffers in Zig from owned results in Rust. The controls live outside both SDK builds.

```sh
# Build the Zig control of v0.46.1 from its unmodified sources with Zig 0.17.1.
L=$(mktemp -d)
git worktree add --detach "$L/zembed" v0.46.1
git clone https://github.com/jeffhajewski/latticedb.git "$L/lattice"
git -C "$L/lattice" checkout --detach 921f123783c2e75012d20a84a9f9cb635f3ef0b9
zig build-exe -OReleaseSafe -fstrip --dep lattice -Mroot="$L/zembed/bench/storage/lattice.zig" \
  -OReleaseSafe --dep compat -Mlattice="$L/lattice/src/storage/memory_vfs.zig" \
  -OReleaseSafe -Mcompat="$L/lattice/src/compat.zig" -femit-bin="$L/bench-lattice"

# Build the Rust controls before pinning the timed processes.
cargo bench --locked --manifest-path bench/storage/Cargo.toml --bench files --no-run

# Run serially on one idle CPU. Rotate the first backend between trials.
library=$(tools/host.sh lib host esnext)
(cd bindings/zig && taskset -c 2 zig build bench-files -Doptimize=ReleaseSafe -Dlibrary="$library")
taskset -c 2 "$L/bench-lattice"
for backend in zembed wasmer vfs; do
  taskset -c 2 cargo bench --locked --manifest-path bench/storage/Cargo.toml \
    --bench files -- "$backend"
done

# Collect nine rotated trials into bench/fs-native.csv, then print the tables.
python3 bench/summary.py fs

# Measure the TypeScript host separately after the SDK build in AGENTS.md.
taskset -c 2 node --import ./bindings/ts/scripts/resolve.ts bindings/ts/scripts/files.ts
```

The [Zig workload](https://github.com/wevm/zembed/blob/v0.46.1/bench/storage/workload.zig) and [Rust driver](storage/files.rs) seed 64 KiB and
8 MiB files with distinct 64-byte ASCII lines. Each process reports the median of seven batch
means after one warm-up. Setup, resets and result checks after a batch fall outside timing.

| Operation | One batch | Check |
| --- | --- | --- |
| `read-64`, `read-64k` | 4,096 aligned reads of 64 bytes or 64 KiB | Compare every warm-up byte with the source. |
| `shift-64k` | 4,096 reads of 64 KiB starting one byte later, on the larger file | Include ranges that cross slabs. |
| `copy-64k` | Same aligned offsets in the input array without a filesystem | Reuse the destination in Zig and allocate a fresh vector in Rust. |
| `replace` | Alternate the reversed and original file for `64 MiB / size + 1` writes | Check the full reversed image and length after each batch. |
| `append-64` | Append 128 consecutive lines, closing each writer | Check the original bytes, every appended line and final length after each batch. |

For read length `n`, shift `s` and file size `b`, use `windows = floor((b - s) / n)` and
offset `((i * 7919) % windows) * n + s`. Divide bytes per read by nanoseconds per read for
decimal GB/s. The copy control measures this working set, not peak DRAM bandwidth.

The [Zig](../bindings/zig/bench/files.zig) and [TypeScript](../bindings/ts/scripts/files.ts) drivers also time four
SDK operations in batches of 4,096. `read-line` selects the penultimate line. `read-edit`
changes one byte there. `resize-first` alternates one-byte growth and shrinkage on the first
line. `append-stream` grows the same file by 2 MiB across eight batches.

Both drivers also measure replacement through the first lookup of the penultimate line.
They toggle its first byte each time and check the result inside the timed loop. Zig runs
`8 MiB / size + 1` operations per batch on one input buffer.

TypeScript runs 1,024 operations at 64 KiB and 16 at 8 MiB. Longer batches reduce timing
noise at the Wasm boundary. After each batch it compares the entire file with the input
outside the timed loop.

- `replace-ascii` times only the write on the same ASCII input in TypeScript.
- `replace-line` uses the numbered ASCII lines.
- `replace-utf8` adds a four-byte scalar at offset 16 in every line.
- `replace-invalid` also sets the penultimate byte of the file to `0xff`. The read must reject
  invalid text outside its requested range.

Compare each workload with itself between builds. The byte-only `replace` alternates two
buffers, so subtracting its time cannot isolate the cost of a line lookup.

TypeScript awaits each call and owns every returned array. It compares aligned reads with
`Uint8Array.slice`. It does not run the native replacement, shifted read or reset append batches.
`pnpm bench:files` runs it in `test:ts:e2e`. The run fails when a 64 KiB read costs more than
three `copy-64k` medians or a 64 KiB `replace-ascii` more than 1.5.

## Compare file systems for JavaScript hosts

[`fs/compare.mjs`](fs/compare.mjs) runs the same path calls on five in-memory file systems that a Node.js harness can hold in its own process. Each trial starts a fresh process per backend and rotates the first backend.

| Backend | Version | Why it is a rival |
| --- | --- | --- |
| Zembed `runtime.fs` | this checkout, `zembed-core` Wasm with `wasm-opt -Oz` | The runtime's private files through the TypeScript SDK |
| Node VFS | Node.js 26.15.1, `node:vfs` `create().promises` behind `--experimental-vfs` | Node's own in-memory file system |
| memfs | 4.80.1, `new Volume().promises` | The most used in-memory `fs` for Node.js |
| just-bash | 3.6.5, `InMemoryFs` | The file system of the sandboxed bash in the shell comparison |
| tmpfs | Linux 6.1, `/dev/shm` through `node:fs/promises` | The kernel's memory file system, with no sandboxing |

Each child seeds 1,457 files: 384 source files of 2 KiB in 24 directories, 1,071 small documents, a 64 KiB file and an 8 MiB file of distinct 64-byte lines. One warm-up batch checks every result's SHA-256 against the source bytes. The median of seven batch means follows. After the batches, each file must hold its original bytes and the log every appended line.

```sh
# Compile the SDK as the package ships, then run seven trials on two cores.
pnpm --dir bench/fs install
for kind in core core-sh core-py; do
  cp "$(tools/host.sh core $kind esnext)" bindings/ts/src/internal/
done
pnpm --dir bindings/ts exec tsc --noEmit false --declaration false --outDir /tmp/zembed-ts
cp bindings/ts/src/internal/*.wasm /tmp/zembed-ts/src/internal/
ZEMBED_BENCH_TS=/tmp/zembed-ts taskset -c 2,3 node --experimental-vfs bench/fs/compare.mjs 7 \
  > bench/fs.csv
python3 bench/summary.py fs
```

Every call awaits a promise. Zembed, Node VFS, memfs and tmpfs return a new buffer per read and copy each write. just-bash keeps the caller's buffer on write and returns its stored buffer on read, so its reads and replacements copy nothing. Node VFS and just-bash copy the whole file on each append, so the 64-byte append grows with the file to 2 MiB.

## Reproduce the Python results

[`python/run.py`](python/run.py) runs the 39 [workloads](python/workloads) in a fresh process per sample, five rounds per interpreter, with a rotating first interpreter. CPython runs each workload once before timing, and its stdout and status set the expected SHA-256. A sample that differs or runs past 60 s fails, and the runner stops timing that interpreter on that workload.

| Interpreter | Version | Build | Command |
| --- | --- | --- | --- |
| Zembed | this checkout | Zig 0.17.1 ReleaseSafe, stripped | [`python/host.zig`](https://github.com/wevm/zembed/blob/v0.46.1/bench/python/host.zig): `Runtime.create` with `python()`, then `runtime.py.exec` |
| CPython | 3.14.7 | `uv python install 3.14` | `python3.14 FILE` |
| PyPy | 7.3.23 for Python 3.11.15 | `uv python install pypy3.11` | `pypy3.11 FILE` |
| RustPython | 0.6.0 | `cargo install rustpython --locked`, Rust 1.100.1 | `rustpython FILE` |
| MicroPython | 1.29.0 | `make -C ports/unix MICROPY_PY_FFI=0`, GCC 14.2.0 | `micropython -X heapsize=128M FILE` |

Zembed runs at the SDK's ceilings, 10 billion fuel and a 64 MiB heap. MicroPython's default heap of 2 MiB fails most workloads, so it runs with 128 MiB. [`bench usage`](../src/apps/bench/usage.blood) starts each command and reports its CPU and peak RSS. Linux counts the exec caller's resident set as a child's starting peak, so a Python runner would add its own 17 MiB to every sample.

```sh
# Install the rivals, build Zembed's host, then run five rounds on one core.
uv python install 3.14 pypy3.11
cargo install rustpython --locked --root ../rp
git clone --depth 1 -b v1.29.0 https://github.com/micropython/micropython ../mp
make -C ../mp/ports/unix submodules && make -C ../mp/ports/unix MICROPY_PY_FFI=0
bench/programs.sh "$BIN" python
taskset -c 2 python3 bench/python/run.py --bench "$BIN/bench" --rounds 5 --samples bench/python.csv \
  zembed="$BIN/bench-python-host" cpython="$(uv python find 3.14)" \
  pypy="$(uv python find pypy3.11)" rustpython=../rp/bin/rustpython \
  micropython="../mp/ports/unix/build-standard/micropython -X heapsize=128M"
python3 bench/summary.py python
```

## Other measurements

```sh
# Filter by name, or compare two builds in alternating rounds. The baseline here is the frozen Zig
# engine of v0.46.1.
"$BIN/bench" cells --zembed "$BIN/zembed-cell" --filter memory --rounds 5
ZIG_BIN="$(tools/reference.sh)"
taskset -c 2 "$BIN/bench" compare --rounds 12 --zembed "$BIN/zembed-cell" --snap "$BIN/cell-snap" \
  --baseline "$ZIG_BIN/zembed-cell" --baseline-snap "$ZIG_BIN/cell-snap"

# Measure lifecycle costs, compressed Wasm size, fleet memory and compiler time.
bench/programs.sh "$BIN" wasm
taskset -c 2 "$BIN/bench" metrics --zembed "$BIN/zembed-cell" --snap "$BIN/cell-snap" \
  --djs "$DJS" --ibex "$IBEX" --wasm zembed="$BIN/zembed-cell.wasm"
for n in 1 100 1000 10000; do taskset -c 2 "$BIN/bench" memory $n; done
taskset -c 2 node --no-warnings tests/migration/fleet.mjs "$BIN/zembed-cell.wasm" 512
taskset -c 2 node --no-warnings bench/compilation.mjs "$(tools/host.sh cell wasm-ts esnext)"
```

The [output](measurements.txt) starts with the 12-round benchmark, then the single-run Uphill metrics, native fleets, Node fleet and compiler probe. Snapshot writes include startup and object creation. Each round writes a fresh image and verifies the resumed output. Size refers to the last image.

Each native fleet uses 64 MiB heap limits. Node 26.13.1 runs two fleets with 1 MiB limits in one Wasm instance. The [compiler probe](compilation.mjs) alternates modes, discards seven warm-up pairs and reports the median of 25 ratios of 40-run medians.

CI alternates builds for 12 pairs. A median regression must exceed both 20% and an absolute threshold of 0.25 ms CPU or 0.5 MiB RSS. `bench compare` applies that bound to every row, measures a row past it twice, and requires at least nine rounds.

## Reproduce the shell results

The shell benchmark ran on the same Linux 6.1.190+ x86-64 Xeon at 2.60 GHz with four virtual CPUs, on 17 December 2026. `taskset` pinned the runner and every child to logical CPUs 2 and 3, since Node, Bun and native pipelines use more than one thread. Nothing else ran. [`bench/shells/README.md`](shells/README.md) pins each shell, its build, the imported cases and their licenses.

```sh
# Build bash 5.3 at patch 9, psh and its Wasm module, then the TypeScript SDK's core.
curl -fsSLO https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz && tar xzf bash-5.3.tar.gz
for i in 1 2 3 4 5 6 7 8 9; do
  curl -fsSL "https://ftp.gnu.org/gnu/bash/bash-5.3-patches/bash53-00$i" | patch -d bash-5.3 -p0
done
(cd bash-5.3 && ./configure --prefix="$PWD/../bash53" && make && make install)
git clone https://github.com/earendil-works/psh ../psh
git -C ../psh checkout 234d9a999dd82bed91046b018feedb2a2016a123
cargo build --manifest-path ../psh/Cargo.toml --release -p psh
(cd ../psh && rustup target add wasm32-unknown-unknown && scripts/build-wasm)
for kind in core core-sh core-py; do
  cp "$(tools/host.sh core $kind esnext)" bindings/ts/src/internal/
done
pnpm --dir bindings/ts exec tsc --noEmit false --declaration false --outDir /tmp/zembed-ts
cp bindings/ts/src/internal/*.wasm /tmp/zembed-ts/src/internal/
pnpm --dir bench/shells install

# Record bash's results, run ten rounds, trace four cases and rebuild the tables.
bench/programs.sh "$BIN" shells
"$BIN/bench" shells --record "$PWD/bash53/bin/bash"
export ZEMBED_BENCH_PSH="$PWD/../psh" ZEMBED_BENCH_TS=/tmp/zembed-ts
taskset -c 2,3 "$BIN/bench" shells --zembed "$BIN/bench-shell-host" --bash "$PWD/bash53/bin/bash" --dash /usr/bin/dash \
  --psh ../psh/target/release/psh --node "$(which node)" --bun "$(which bun)" \
  --psh-checkout ../psh --rounds 10 --samples bench/shells.csv
taskset -c 2,3 python3 bench/shells/trace.py /tmp/zembed-shells \
  zembed=native="$BIN/bench-shell-host" bash=native="$PWD/bash53/bin/bash" \
  psh=native=../psh/target/release/psh zembed=node=node just-bash=node=node psh=node=node
uv run --with matplotlib==3.11.2 python bench/shells/plot.py > bench/shells.md
```

The samples in `bench/shells.csv` hold one row per run: spawn-to-exit wall time, child CPU and peak RSS from `wait4`, and the host's own runtime creation and script times. Native rows have no host times, so their script time is the wall time. A warm case's row also holds the median of its later runs. The traces in `bench/shells/trace.csv` sum RSS and cumulative CPU over each process tree every 5 ms.

## Uphill compares each workload separately

Cells keeps its 15 series, including native startup, seven CPU scripts, thaw and the gzip download. Benchmarks adds the remaining 35 native times and all 44 Wasm times. Wasm counts raw bytes after optimization for both shipped modules.

Native execution covers elapsed time for scripts and snapshot writes, and child CPU for sessions. Wasm execution times starts, resolutions, snapshot writes and thaws without Node startup or pipe waits. Both hosts check the same results. The three soak cases stay opt-in.

Each host reports wall time from spawn to exit and peak RSS for all 44 workloads. Each workload runs in a fresh process, including separate processes for snapshot write and thaw. Both Wasm process metrics include Node. The separate Wasm execution series retains one shared reactor per round.

Each workload has [wall time and peak RSS targets](../.agents/uphill/uphill.baseline.yaml) for both hosts. Uphill scores all four metrics but excludes them from the category average to avoid counting elapsed time twice.

Uphill compares each item in eight alternating pairs. CI flags time or RSS increases of at least 20% with agreement in seven pairs, missing measurements or process targets and any bundle growth.

The PR comment covers Cells, Benchmarks and Wasm. Open Benchmarks in the HTML report and expand a metric for individual workloads. The Source metrics job compares the other categories and uploads its report separately. Main records all categories in one note.

CI runs isolated Wasm processes on a separate runner. It alternates revisions in Uphill's order and appends one sample per revision per round. Both revisions use the same benchmark driver and their own engines.

```sh
# Compare two revisions with the benchmark driver, then check the individual changes.
npx --yes uphill@0.0.15 --compare HEAD
jq -e -f bench/regressions.jq .uphill/report.json
```
