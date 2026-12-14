# Zembed benchmarks

[OS programs](#os-programs) · [Code Mode](#code-mode-benchmarks) · [Private filesystem](#private-filesystem) ·
[CI checks](#uphill-compares-each-workload-separately)

## OS programs

The [shell](shell/programs.md), [Python CLI](python/programs.md) and [library](pylib/programs.md)
tables compare median CPU, elapsed time and peak RSS for each program on one core.
Native led all three measures on 30 shell, 20 Python CLI and 18 library workloads.
Dash was smaller. CPython beat Node/Wasm on all six JSON workloads.

The [reproduction guide](python/reproduce.md) lists the commands and data sources.
The [historical tables](programs.md) include private files against Node.
The quick CI check below measures the candidate alone.

The [utility tables](utils/results.md) compare 87 jobs with host commands and 66 with BusyBox.
Zembed used less CPU than all 87 host commands. BusyBox used less CPU in 20 cases and less
peak memory in five. One CPU median tied. Each [sample](utils/programs.csv) includes startup.

| Workload | Alternatives | Result |
| --- | --- | --- |
| [Publish a reviewed fork](forks/results.md) | SQLite in memory | Zembed led all six CPU and wall medians. |
| [Mounted files](mounts/nanocode/results.md) | Direct Nanocode | Direct access skipped receipt sync and led all 12 CPU and wall medians. |
| [Two cat jobs](jobs/pairs.md) | BusyBox, dash with GNU cat | BusyBox used less peak memory at all three sizes. |
| [Resume a pipeline](recovery/pairs.md) | Node with V8 serialization and SQLite | Node won CPU and wall for 50 machines. |
| [Loopback downloads and Git](network/programs.md) | curl, Wget, Git | Native clients won every cold comparison with the Node SDK. |
| [Native network jobs](network/native.md) | curl, Wget, Git | Zig won CPU and peak RSS on POST and Git heads but lost elapsed time. |

The [mixed workload](os/README.md) compares Zig, Rust and Wasm with Nanocode and Linux.
It measures cold and warm passes, resume and concurrent bursts separately.

The older controls below use `ff7c136` on a shared four-vCPU Linux x86-64 orb with a 2.60 GHz Xeon.
Each section pins its subjects to one CPU. Other cores ran builds and measurements.
The links include commands, controls, losses and raw data. Each row compares medians within one workload.

| Program | Workload | Zembed | Control | Loss or limit |
| --- | --- | ---: | ---: | --- |
| [File tools](files-tools.md) | One owner, literal grep | 256 µs | Node 1,052 µs | Setup took 13.02 vs 1.50 ms. Node used less peak RSS at every width. |
| [Jobs](jobs/README.md) | Warm 50-session batch, 64 KiB each | 2.349 ms | Pipe 0.700 ms, copy 0.241 ms | Both controls used less CPU and live RSS in all 246 comparisons. |
| [Shell](shell/README.md) | One numeric pipeline, spawn to exit | 0.490 ms | psh 2.223 ms | Dash was smaller and cheaper per extra command list. |
| [Python libraries](pylib/README.md) | Cold JSON CPU | Native 1.582 ms, Node/Wasm 90.804 ms | CPython 25.226 ms, Nanocode CLI 74.071 ms | Node/Wasm also lost on JSON and dot RSS. |

[Python CLI and SDK files](python/README.md) have separate historical runs. The shell and Python
references use the pinned Nanocode CLIs, not embedded adapters. The plot comparison omits labels
and storage on the candidate. No row establishes durable recovery, concurrent throughput or full compatibility.

### Run the combined checks

Use Linux x86-64, Zig 0.17.1, Binaryen 133, Node 26.13.1, pnpm 12.18.0, Python 3.13,
GCC with static libc, Debian's `libsqlite3-dev` and `jq`. The quick run needs no reference
checkout, Python wheels or Cargo. It uses the lowest CPU in the allowed affinity mask.

```sh
# Rebuild after each change. Keep the prebuilt setting local to this invocation.
set -eu
pnpm --dir bindings/ts install --frozen-lockfile
sh bench/os-build.sh
OS_METRICS_BUILT=1 npx --yes uphill@0.0.14 --compact os
jq -e -f bench/os-coverage.jq .uphill/report.json
```

For one sample, run `OS_METRICS_BUILT=1 python3 -I bench/os.py` after the build.
Each pass writes new raw files and metrics under `zig-out/os/samples-*/`. The driver selects
candidate rows by subject, operation and width. It never reads committed measurements.

Uphill tracks 82 wall, 82 CPU, 58 RSS and five size items. Each pass runs one round for
files, shell and Python, 21 fork pairs and 41 job rounds. The job reports live RSS.
The shell fleet reports its largest child peak. The other rows report process peaks.

CI checks coverage on the current revision separately from the eight-pair JavaScript and file gates.
The OS series has no timing targets yet. On old main the OS programs have no samples.
Do not use `OS_METRICS_BUILT` for comparisons that need a fresh worktree build.

## Code Mode benchmarks

| Lowest median across 29 scripts | zembed `780eaa2` | djs `21eda41a` | Ibex `97a44c3` | QuickJS `1febd3c` |
| :--- | ---: | ---: | ---: | ---: |
| CPU time | **27** | 0 | 2 | 0 |
| Elapsed time | **27** | 0 | 2 | 0 |
| Peak resident memory | **28** | 0 | 0 | 1 |

All 1,392 script runs matched the expected output. Each engine ran each script 12 times on the same Linux x86-64 core. The counts rank medians, including close results like map churn (13.265 vs 13.271 ms elapsed).

[All medians](results.md) · [Eight heap limits](heaps.md) · [Method and builds](METHOD.md) · [Raw samples](samples.csv)

### CPU time: zembed leads on 27 scripts, Ibex on both rotations

![CPU time by live object count](charts/memory-live-cpu_ms.png)

| Process CPU (ms) | zembed | djs | Ibex | QuickJS |
| :--- | ---: | ---: | ---: | ---: |
| Start and print 1 | **0.361** | 1.418 | 6.868 | 1.290 |
| 3 million loop iterations | **0.507** | 173.221 | 54.934 | 80.871 |
| 40,000 JSON rows | **17.406** | 34.177 | 23.547 | 61.578 |
| 50,000 promise waits | **5.864** | 11.619 | 15.462 | 21.606 |
| Sort 100,000 objects | **130.994** | 323.286 | 204.276 | 182.564 |
| Search a log line 1,000 times | **4.740** | 21.738 | 63.613 | 136.014 |
| Insert 100,000 map entries, keep 1,000 | **12.896** | 33.793 | 15.299 | 13.159 |
| Rotate 160 batches of 5,000 objects | 131.764 | 227.174 | **70.567** | 156.229 |
| Cycle through 64 buffers | 81.444 | 107.790 | **38.629** | 54.925 |

### Peak RSS: zembed leads on 28 scripts, QuickJS on object rotation

![Peak resident memory by buffer size](charts/memory-u8-peak_mib.png)

| Peak RSS (MiB) | zembed | djs | Ibex | QuickJS |
| :--- | ---: | ---: | ---: | ---: |
| Start and print 1 | **2.141** | 4.928 | 10.945 | 3.916 |
| Sort 100,000 objects | **23.434** | 28.162 | 30.543 | 24.840 |
| Rotate 160 batches of 5,000 objects | 9.707 | 9.660 | 34.004 | **7.383** |
| Touch one 16 MiB buffer | **18.301** | 21.328 | 27.023 | 19.740 |
| Cycle through 64 buffers of 1 to 8 MiB | **17.252** | 26.436 | 36.982 | 21.920 |

### Memory after 51.2 million objects or 9,216 buffers

| Median RSS during 1 s idle (MiB) | zembed | djs | Ibex | QuickJS |
| :--- | ---: | ---: | ---: | ---: |
| Object rotation | 10.45 | 9.83 | 34.23 | **7.21** |
| Buffer rotation | 17.30 | 26.68 | 37.01 | **3.94** |

![Resident memory over elapsed time during buffer rotation](charts/pages.png)

![Resident memory over elapsed time during object rotation](charts/batches.png)

Each line ends after one idle second, before shutdown.

[Buffer CPU](charts/pages-cpu.png) · [Object CPU](charts/batches-cpu.png) · [Trace data](trace.csv) · [Method](METHOD.md#reproduce-the-memory-traces)

### 20 MiB was the smallest tested heap that ran all 45 workloads

| zembed heap limit (MiB) | 4 | 8 | 16 | 20 | 24 | 32 | 64 (default) | 128 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Passed out of 45 | 40 | 41 | 43 | 45 | 45 | 45 | 45 | 45 |
| Buffer rotation peak RSS (MiB) | OOM | OOM | 17.25 | 17.25 | 17.25 | 17.25 | 17.25 | 17.25 |
| Object rotation peak RSS (MiB) | 5.58 | 9.58 | 9.70 | 9.70 | 9.70 | 9.71 | 9.70 | 9.71 |

All 16 sessions passed at 4 MiB. At 16 MiB, the object sort and the 16 MiB array still ran out of heap.

[Rotation CPU](charts/heap-cpu_ms.png) · [Rotation peak RSS](charts/heap-peak_mib.png) · [All 2,880 runs](heaps.md)

### Long sessions on zembed

| Work in one process | Cells | Total CPU (ms) | Peak RSS (MiB) |
| :--- | ---: | ---: | ---: |
| 50,000 increments of one stored counter | 50,000 | 441.946 | 2.34 |
| 10 million labeled objects | 1,000 | 1,330.095 | 3.65 |
| 128,000 sequential tool calls | 1,000 | 335.011 | 2.42 |

Only zembed runs the persistent cell protocol here. The other three commands start a new process per script. [Long-session samples](soak.csv)

Extended traces: 400,000 counter cells, 3,000 object cells and 10,000 tool cells. [CPU over time](charts/sessions-cpu.png) · [RSS over time](charts/sessions-rss.png)

### All 13 standard sessions on zembed

| Session | Cells | Work per cell | Total CPU (ms) | Peak RSS (MiB) |
| :--- | ---: | :--- | ---: | ---: |
| Cold | 1 | Store 42 | 0.275 | 2.20 |
| Warm | 100 | Store 42 | 1.072 | 2.34 |
| Numeric | 1 | Sum 500,000 integers | 0.279 | 2.20 |
| Loops | 20 | Sum 500,000 integers | 0.527 | 2.34 |
| Heap | 1 | Build and read 10,000 objects | 1.858 | 3.51 |
| Objects | 20 | Build and read 10,000 objects | 27.464 | 3.65 |
| Sequential | 1 | Await 128 echoes | 0.682 | 2.28 |
| Tools | 20 | Await 128 echoes | 7.150 | 2.42 |
| Parallel | 1 | Settle 64 calls in reverse | 0.755 | 2.33 |
| Yield | 1 | Emit text before and after yield | 0.292 | 2.21 |
| Store | 100 | Increment one counter | 1.223 | 2.34 |
| Store-long | 1,000 | Increment one counter | 9.507 | 2.34 |
| Journal | 2 | Record 128 answers, then replay | 1.112 | 2.42 |

### Snapshots with 20,000 live objects

| Operation | zembed | djs |
| :--- | ---: | ---: |
| Start, build objects and write (ms elapsed) | **13.333** | 16.914 |
| Snapshot size (bytes) | **298,415** | 603,178 |
| Restore and finish in a fresh process (ms elapsed) | **3.358** | 26.000 |

Both engines paused on a tool call. All 24 restores returned `20001`. [Write by run](charts/snapshot-write.png) · [Restore by run](charts/snapshot-thaw.png)

### Memory across live cells

| Native cells | Waiting PSS (MiB) | After recycle PSS (MiB) |
| ---: | ---: | ---: |
| 1 | 2.45 | 2.54 |
| 100 | 8.79 | 8.85 |
| 1,000 | 65.40 | 65.47 |
| 10,000 | 631.61 | 631.68 |

PSS counts shared pages once. In a separate Wasm run with 512 cells, Node used 164.16 MiB RSS after the second recycle.

### Cell and compiler costs

| zembed operation | Result |
| :--- | ---: |
| Warm cell, median of 20 | 11 µs |
| Host call, 200 sequential calls per cell | 6.4 µs per call |
| JavaScript Wasm module, gzip level 9 | 401,948 bytes |
| Typed filter, TypeScript / JavaScript compile time | 1.233× |
| 32 comparisons, TypeScript / JavaScript compile time | 1.074× |

[Runner output](measurements.txt) · [Fleet and compiler probes](METHOD.md#other-measurements)

## Private filesystem

The benchmark uses one writer and a warm in-memory file at `/work/log` with zembed `6161d51`.
Each call uses a path. The timings exclude disk I/O, durable commits and startup.

Trials rotate the order of fresh processes on one Linux x86-64 Xeon core.
Each process discards one warm-up batch and reports the median of seven batch means.
The [README](../README.md#filesystem-performance) divides each alternative’s median across
trials by zembed’s before rounding.

[Method and builds](METHOD.md#measure-private-files) ·
[Storage study](../specs/core/003-files/research/evidence/native-storage.md) ·
[Raw samples](../specs/core/003-files/research/evidence/replacement-paths.csv)

### Native reads, appends and replacements

Compare each SDK with the library alongside it. [Zig](storage/workload.zig) reuses a caller
buffer for reads (36 trials per backend). [Rust](storage/files.rs) returns a new vector per
read (42 trials per backend).

| Operation | File | zembed (Zig) | LatticeDB MemoryVfs | zembed (Rust) | Wasmer `virtual-fs` |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Read 64 B | 8 MiB | **78 ns** | 200 ns | **134 ns** | 300 ns |
| Read 64 KiB | 8 MiB | **2.836 µs** | 3.390 µs | **2.858 µs** | 2.967 µs |
| Read 64 KiB, offset by 1 B | 8 MiB | **2.900 µs** | 3.524 µs | **2.949 µs** | 2.986 µs |
| Append 64 B | 8 MiB | **80 ns** | 409 ns | **152 ns** | 252 ns |
| Replace file | 64 KiB | **1.440 µs** | 2.253 µs | **1.559 µs** | 1.632 µs |
| Replace file | 8 MiB | **553 µs** | 956 µs | **619 µs** | 896 µs |

A direct 64 KiB copy at the same aligned offsets took 2.575 µs in Zig and 2.606 µs in Rust.
The control keeps each SDK’s buffer ownership and skips the filesystem.

### TypeScript replacements on Wasm

Native trials alternate the original bytes and their reverse. Node.js and Bun alternate
ASCII lines and `0xfe` bytes over seven trials per backend. Both hosts await each write
and check the entire file after each batch.

| Host | File | zembed | Node VFS | memfs 4.80.1 |
| :--- | ---: | ---: | ---: | ---: |
| Node.js 26.13.1 | 64 KiB | **3.04 µs** | 14.82 µs | 20.18 µs |
| Node.js 26.13.1 | 8 MiB | **686 µs** | 2,816 µs | 4,020 µs |
| Bun 1.4.4 | 64 KiB | **5.43 µs** | N/A | 18.46 µs |
| Bun 1.4.4 | 8 MiB | **899 µs** | N/A | 1,449 µs |

### Text reads and edits

On an 8 MiB file with a warm line index, [Zig](files.zig) read the penultimate line in 172 ns.
A read and a versioned one-byte edit on that line took 317 ns together.
A read and a one-byte change in the first line’s length took 699 ns.

A byte write can defer indexing until the first text read. This separate workload changes
one buffer, replaces the file and reads the penultimate line. The
[TypeScript results](../bindings/ts/scripts/files.ts) cover 21 trials per host.

| Replace 8 MiB and read one line | Zig | Node.js (Wasm) | Bun (Wasm) |
| :--- | ---: | ---: | ---: |
| ASCII | 489 µs | 1,265 µs | 1,184 µs |
| One four-byte UTF-8 character per line | 1,297 µs | 3,438 µs | 3,013 µs |

## Uphill compares each workload separately

Cells keeps its 15 series, including native startup, seven CPU scripts, thaw and the gzip download. Benchmarks adds the remaining 35 native times and all 44 Wasm times. Wasm counts raw bytes after optimization for both shipped modules.

Native execution covers elapsed time for scripts and snapshot writes, and child CPU for sessions. Wasm execution times starts, resolutions, snapshot writes and thaws without Node startup or pipe waits. Both hosts check the same results. The three soak cases stay opt-in.

Each host reports wall time from spawn to exit and peak RSS for all 44 workloads. Each workload runs in a fresh process, including separate processes for snapshot write and thaw. Both Wasm process metrics include Node. The separate Wasm execution series retains one shared reactor per round.

Each workload has [wall time and peak RSS targets](../.agents/uphill/uphill.baseline.yaml) for both hosts. Uphill scores all four metrics but excludes them from the category average to avoid counting elapsed time twice.

Uphill compares each item in eight alternating pairs. CI flags time or RSS increases of at least 20% with agreement in seven pairs, missing measurements or process targets and any bundle growth.

Private filesystem tracks 25 medians from [the Zig SDK driver](files.zig) at 64 KiB and 8 MiB.
Each median covers seven warm batches. The copy controls use the same offsets and destination
as aligned 64 KiB reads. Run `npx --yes uphill@0.0.14 --compare HEAD files` for this category alone.

The PR comment covers Cells, Benchmarks, Private filesystem and Wasm. Source metrics compares
the source packs. OS program metrics uploads its own report and samples outside the main note.

CI runs isolated Wasm processes on a separate runner. It alternates revisions in Uphill's order and appends one sample per revision per round. Both revisions use the same benchmark driver and their own engines.

```sh
# Compare two revisions with the benchmark driver, then check the individual changes.
npx --yes uphill@0.0.14 --compare HEAD
jq -e -f bench/regressions.jq .uphill/report.json
```
