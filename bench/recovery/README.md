# Durable recovery against a checkpointed copy

Run from the zembed root on Linux. Use Node 26.13.1 with `node:ffi` and `node:sqlite`, Zig 0.17.1,
Binaryen 133, Make and `taskset`. Select one available CPU. Run without other benchmarks.

```sh
# Build both implementations, then rotate their order over twenty rounds.
make -C bench/recovery
(cd bench/recovery && taskset -c 2 node run.mjs 20 zig-out/rerun)
```

The last argument sets the output prefix. The recorded run pinned all workers to CPU 2.
Concurrent verification shared CPU time, memory and disk with the benchmark.
These measurements include contention, not isolated machine performance.

[Host metadata](samples.host.json) identifies the input and binaries by SHA-256.
Native uses stripped ReleaseSafe shared libraries through Node FFI. Wasm uses stripped ReleaseSmall
modules with `wasm-opt -Oz` under V8. Size excludes Node and SQLite.
The recorded copy-only registry used a 128 KiB stack. The script registry needs 512 KiB for the Python compiler.

## Workload

1. **Save.** A fresh Node process creates one SQLite database in WAL mode with `synchronous=FULL`.
   Each of 1, 10 or 50 machines receives 4,096 bytes from `LICENSE-APACHE` at offset `128*i`.
   Each creates a job, starts a pipe, reserves one step, advances and suspends. The process exits.
2. **Resume.** Another process opens that database, loads each head once, claims it and inspects it.
   Each step reserves, advances and inspects until exit. Final stdout must equal stdin.
3. **Check.** A primary key guards creation. Each later publication must change exactly one row by
   token compare-and-swap. Only that success updates the local head. Every write commits separately.
   A refusal, timeout, output mismatch or cadence change fails the run and suppresses metrics.

The [control](copy.zig) copies a prefix in twelve chunks. Its head carries two state bytes and one
array with output and remaining input. The pipeline takes twelve steps for this input, so both pay
five commits to suspend and 23 to restore and finish. A direct copy needs fewer commits.

The M6 kernel schedules two `cat` processes. Both run the real utility continuation through
[`pollCat`](../../src/utils/jobs.zig). Only zembed checks a digest and enforces grants, identity
and fuel.

Partial stdout differs. The comparison matches final output and commit counts, not semantics.
The test covers clean release and process restart, not power loss, takeover or competing owners.

The samples used a 16 KiB ABI buffer on both sides. Both now reserve 50 KiB.
zembed restores live spans without first filling
inactive slots. Sessions run serially. Filesystem caches can survive between processes.

## Resume results

All 480 phase samples succeeded on 14 December 2026. The workers resumed 4,880 jobs across
four subjects. Each row reports milliseconds per batch and median process peak RSS in decimal MB.

| Host | Jobs | Wall p50 | Wall p95 | CPU p50 | RSS MB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Copy native | 1 | 12.86 | 31.68 | 3.64 | 53.3 |
| zembed native | 1 | 14.20 | 26.94 | 4.64 | 53.4 |
| Copy native | 10 | 95.04 | 183.18 | 21.24 | 55.1 |
| zembed native | 10 | 105.94 | 181.41 | 30.85 | 55.6 |
| Copy native | 50 | 456.09 | 576.28 | 91.14 | 59.7 |
| zembed native | 50 | 555.22 | 740.72 | 152.05 | 59.7 |
| Copy Wasm | 1 | 10.55 | 14.84 | 2.51 | 53.6 |
| zembed Wasm | 1 | 18.14 | 27.91 | 8.85 | 59.6 |
| Copy Wasm | 10 | 96.65 | 140.59 | 19.24 | 55.7 |
| zembed Wasm | 10 | 121.97 | 183.73 | 39.60 | 61.5 |
| Copy Wasm | 50 | 442.94 | 581.44 | 92.14 | 64.0 |
| zembed Wasm | 50 | 580.26 | 688.51 | 171.71 | 65.4 |

The control used less median wall time and CPU in every resume row. For 50 jobs, zembed took
1.22 times the native control's median wall time and 1.31 times the Wasm control's.
Native and Wasm use different safety modes, allocators and call boundaries.

zembed retained 4,313 bytes per job against 4,098 for the control. Both database files occupied
245,760 bytes at 50 jobs. Native libraries measured 230,256 versus 201,952 bytes.
Wasm modules measured 18,494 versus 473 bytes, or 8,127 versus 345 bytes under gzip.

## Measurements

- **[Samples](samples.jsonl).** Each row covers a whole batch and phase. `wallMs` and user plus
  system `cpuMs` cover the job loop, including SQLite calls, ABI copies and result checks.
  They exclude startup, compilation, input preparation, database setup, retention queries and close.
- **Process.** `processMs` spans spawn to exit, including any `perf` wrapper. `peakBytes` reports
  Linux process high-water RSS through loop completion, including Node, SQLite and engine pages.
  Compare implementations within each host, not standalone native memory against V8.
- **Counters.** When `perf stat` accepts user cycles, instructions or cache misses, rows include
  whole-process counts for available events. This orb exposes no CPU PMU and lacks `perf`.
  Null means unavailable, not zero.
- **Storage.** `retained` sums head lengths across all rows. `dbBytes` measures the database file
  after close. Neither measures total write traffic.
- **[Summary](samples.summary.json).** Pairs show nearest-rank p50 and p95 across twenty independent
  batches, ranks 10 and 19. This small sample cannot resolve rare tails. The orb shares hardware.
- **[Uphill](uphill.yaml).** The category fragment consumes [metric lines](samples.metrics) for
  resume wall p50 and p95, median CPU, peak RSS and retained bytes, plus raw module size.
  The runner appends them to an absolute `UPHILL_METRICS` path when set. It sets no targets.
