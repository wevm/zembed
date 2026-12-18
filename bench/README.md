# Zembed benchmarks

[Code Mode](#code-mode-benchmarks) · [Shells](#shell-benchmarks) ·
[Private filesystem](#private-filesystem) · [CI checks](#uphill-compares-each-workload-separately)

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

### Shell and Python replays stay linear in their answers

| Interpreter | Answers | Replay (ms) | Per answer (µs) |
| :--- | ---: | ---: | ---: |
| sh | 32 | 10.755 | 336.1 |
| sh | 64 | 14.443 | 225.7 |
| sh | 128 | 15.840 | 123.7 |
| sh | 256 | 21.545 | 84.2 |
| py | 32 | 29.289 | 915.3 |
| py | 64 | 35.323 | 551.9 |
| py | 128 | 35.877 | 280.3 |
| py | 256 | 36.349 | 142.0 |

Each row records a script that waits on n host calls in turn, then replays it from its n answers in one pass. A pass costs about 10 ms in the shell and 29 ms in Python.

Previously each answer reran the script from the start, and 256 shell answers took 3,857 ms. Each figure is a median of 5 ReleaseSafe runs on a 4-vCPU orb (`zig build bench-replay -Doptimize=ReleaseSafe`).

## Shell benchmarks

| Cases with the lowest median, of 75 | Zembed `6dd6518` | bash 5.3 | dash | psh `234d9a99` | just-bash 3.6.5 |
| :--- | ---: | ---: | ---: | ---: | ---: |
| Native script time | **72** | 0 | 1 | 0 | n/a |
| Native process wall time | 30 | 2 | **32** | 9 | n/a |
| Native peak RSS | 22 | 12 | **39** | 0 | n/a |
| Node.js script time | **65** | n/a | n/a | 5 | 3 |
| Node.js process wall time | 17 | n/a | n/a | **56** | 0 |
| Node.js peak RSS | 5 | n/a | n/a | **68** | 0 |
| Bun script time | **64** | n/a | n/a | 6 | 3 |
| Bun process wall time | **28** | n/a | n/a | 26 | 19 |
| Bun peak RSS | 24 | n/a | n/a | 13 | **36** |

Zembed's output and status matched bash 5.3 on all 75 cases on every host. psh matched 72 natively and 71 on Wasm, and just-bash matched 59. dash runs the 49 cases without bash syntax. The runner stops timing a shell on a case it fails.

Script time leaves out process start and sandbox creation for the sandboxed shells. Native bash, dash and psh run each script as a process, so their script time is their process time. Process wall time and peak RSS cover every shell from spawn to exit.

[All medians](shells.md) · [Method, pins and provenance](shells/README.md) · [Raw samples](shells.csv) · [Cases](shells/cases.txt)

### Zembed runs most scripts fastest on every host

![Native script time per case](charts/shells-native.png)

![Node.js script time per case](charts/shells-node.png)

| Script (ms) | bash 5.3 | dash | Zembed | psh | Zembed (Node.js) | psh (Node.js) | just-bash (Node.js) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `true;` 100,000 times in one command | 207 | 35.3 | **32.0** | 151 | 111 | 283 | fails |
| 200,000 arithmetic updates | 461 | n/a | **233** | 551 | 521 | 1,002 | 2,411 |
| Recursive fib 20, 21,891 calls | 205 | n/a | **72.8** | 157 | 269 | 367 | 1,531 |
| case over 30,000 words | 99.9 | n/a | **61.0** | 148 | 193 | 319 | 836 |
| $(basename) and $(dirname) for 384 files | 783 | 585 | **9.36** | 13.0 | 56.8 | 48.3 | 236 |
| tr a-z A-Z on 1 MiB | 4.87 | 4.03 | **2.09** | 16.2 | 19.8 | 45.1 | 113 |
| find -name '*.json' -type f | 6.34 | 5.48 | **2.46** | 8.24 | 23.1 | 46.3 | 130 |
| grep -rn TODO src | 9.05 | 8.20 | **3.43** | 11.4 | 22.7 | 46.8 | 95.5 |
| jq group_by on 8,000 events | 45.0 | 44.3 | **26.7** | 43.0 | 67.2 | 106 | fails |
| awk group-by over 20,000 CSV rows | 12.7 | 12.2 | **12.1** | 20.2 | 51.0 | 77.5 | 400 |
| Ten-stage pipeline over a log | 30.2 | 28.7 | **27.6** | 81.4 | 90.4 | 207 | fails |
| git init, add, commit, status, diff, log, commit | 125 | 125 | **52.0** | 117 | 187 | fails | fails |
| cat 4.4 MB to stdout | 8.48 | 7.28 | **4.51** | 8.92 | 46.1 | 21.9 | 119 |
| pipefail over 500 failing pipelines | 603 | n/a | **6.82** | 69.6 | 39.0 | 84.5 | 255 |

Zembed runs every utility inside the sandbox, so a substitution or a pipeline stage costs no process. bash and dash fork for each `$(basename)`, which explains the 783 ms. psh times out on the 50,000-element array, and just-bash misses 16 cases, including `expansion`, `pipeline` and `git`.

### Seeding files costs Zembed its process time

| Process wall (ms) | bash 5.3 | dash | Zembed | psh | Zembed (Node.js) | psh (Node.js) | just-bash (Node.js) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 1.75 | **1.26** | 1.29 | 2.96 | 84.9 | 66.1 | 170 |
| Start with 1,455 files and run true | 1.86 | **1.28** | 19.8 | 2.98 | 222 | 121 | 217 |
| grep -rn TODO src | 9.05 | **8.20** | 23.6 | 11.4 | 237 | 164 | 303 |
| jq group_by on 8,000 events | 45.0 | 44.3 | 46.3 | **43.0** | 316 | 219 | fails |
| Ten-stage pipeline over a log | 30.2 | **28.7** | 47.6 | 81.4 | 300 | 321 | fails |

| Peak RSS (MiB) | bash 5.3 | dash | Zembed | psh | Zembed (Node.js) | psh (Node.js) | just-bash (Node.js) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Start and run true, no files | 3.39 | **3.28** | 3.28 | 6.01 | 65.1 | 64.3 | 84.2 |
| Start with 1,455 files and run true | 3.39 | **3.29** | 25.2 | 6.01 | 138 | 83.2 | 97.6 |
| grep -rn TODO src | 3.47 | **3.41** | 26.0 | 10.2 | 148 | 89.7 | 109 |
| jq group_by on 8,000 events | 12.0 | **11.9** | 46.0 | 17.2 | 177 | 93.8 | fails |
| Ten-stage pipeline over a log | 3.87 | **3.83** | 33.9 | 12.6 | 164 | 104 | fails |

Without files, Zembed starts natively in 1.29 ms and 3.28 MiB, against dash's 1.26 ms and 3.28 MiB. With the 1,455-file fixture, its process takes 19.8 ms. Creating the sandbox and running `true` take 8.12 ms of that. Process start and reading the files from disk take the rest.

The native shells start in a copy of the fixture that the runner makes before the clock starts, and they read files only on demand. Zembed's private volume holds every seeded byte in memory, which accounts for the 25 MiB.

Memory over time: [expansion](charts/shells-expansion-rss.png) · [jq select](charts/shells-jq-select-rss.png) · [sort and uniq](charts/shells-sort-uniq-rss.png) · [cat](charts/shells-cat-out-rss.png) · CPU over time: [expansion](charts/shells-expansion-cpu.png) · [jq select](charts/shells-jq-select-cpu.png) · [sort and uniq](charts/shells-sort-uniq-cpu.png) · [cat](charts/shells-cat-out-cpu.png) · [Trace data](shells/trace.csv)

On Wasm, creating a sandbox with the fixture takes 133 ms on Node.js and 150 ms on Bun, against 8.12 ms natively. The TypeScript SDK sends each seeded file to the core as base64 inside a JSON request, and the core decodes it again. The native host passes byte slices.

Stdout returns the same way. The core escapes 4.4 MB of `cat` output into a JSON reply, and the SDK decodes and parses it, so Zembed takes 46.1 ms on Node.js against psh's 21.9 ms. The 3.4 MB of `seq` output loses the same way, 59.9 ms against 45.7 ms.

Three substitution scripts and the two empty starts also lose to psh on Node.js, by 6% to 31%. This run did not profile them.

### Download size

| Sandboxed shell | Shipped files | Bytes | Gzip bytes |
| :--- | :--- | ---: | ---: |
| Zembed | `zembed-core-sh.wasm` and the compiled SDK | 3,047,101 | 1,447,183 |
| psh | `psh.wasm` and `js/psh.mjs` | 5,634,076 | 1,948,474 |
| just-bash | `dist/bundle/browser.js` | 1,314,287 | 369,813 |

Zembed's module includes the JavaScript engine and the shell's utilities. just-bash's bundle loads chunks on demand and imports `diff`, `sprintf-js` and `turndown` from npm, which the table leaves out. `gzip -9` measured each file.

### Method

Each sample runs one script in a fresh process, and each shell ran each case 10 times in rotating order. The runner compares stdout and status with bash 5.3's recorded result. The shells ran on two pinned cores (`taskset -c 2,3`) of a 4-vCPU Intel Xeon at 2.60 GHz in an orb, under Linux 6.1, Node.js 26.13.1 and Bun 1.4.4.

[`shells/README.md`](shells/README.md) holds the commands that rerun the comparison and rebuild these tables. `zig build shell-metrics` runs Zembed's 17 metric cases for Uphill's Shells category.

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

The PR comment covers Cells, Benchmarks and Wasm. Open Benchmarks in the HTML report and expand a metric for individual workloads. The Source metrics job compares the other categories and uploads its report separately. Main records all categories in one note.

CI runs isolated Wasm processes on a separate runner. It alternates revisions in Uphill's order and appends one sample per revision per round. Both revisions use the same benchmark driver and their own engines.

```sh
# Compare two revisions with the benchmark driver, then check the individual changes.
npx --yes uphill@0.0.15 --compare HEAD
jq -e -f bench/regressions.jq .uphill/report.json
```
