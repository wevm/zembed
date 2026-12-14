# Durable recovery against a checkpointed copy

Run from the zembed root on Linux. Use Node 26.13.1 with `node:ffi` and `node:sqlite`, Zig 0.17.1,
Binaryen 133, Make and `taskset`. Select one available CPU. Run without other benchmarks.

```sh
# Build both implementations, then rotate their order over twenty rounds.
make -C bench/recovery
(cd bench/recovery && taskset -c 2 node run.mjs 20 zig-out/rerun)
```

The last argument sets the output prefix. The recorded run pinned all workers to CPU 2.
Concurrent verification builds ran on other CPUs. Shared caches, memory and disk can affect times.

[Host metadata](samples.host.json) identifies the input and binaries by SHA-256.
Native uses stripped ReleaseSafe shared libraries through Node FFI. Wasm uses stripped ReleaseSmall
modules with a 128 KiB stack and `wasm-opt -Oz` under V8. Size excludes Node and SQLite.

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

Only zembed schedules two `cat` processes, checks a digest and enforces grants, identity and fuel.
Partial stdout differs. The comparison matches final output and commit counts, not semantics.
The test covers clean release and process restart, not power loss, takeover or competing owners.

Both implementations use a 16 KiB ABI buffer. zembed restores live spans without first filling
inactive slots. Sessions run serially. Filesystem caches can survive between processes.

## Resume results

All 480 phase samples succeeded on 14 December 2026. The workers resumed 4,880 jobs across
four subjects. Each row reports milliseconds per batch and median process peak RSS in decimal MB.

| Host | Jobs | Wall p50 | Wall p95 | CPU p50 | RSS MB |
| --- | ---: | ---: | ---: | ---: | ---: |
| Copy native | 1 | 11.59 | 17.67 | 3.22 | 53.1 |
| zembed native | 1 | 12.87 | 16.76 | 4.33 | 53.2 |
| Copy native | 10 | 104.01 | 124.48 | 20.71 | 54.9 |
| zembed native | 10 | 116.43 | 152.30 | 32.02 | 55.4 |
| Copy native | 50 | 443.05 | 525.11 | 85.29 | 59.5 |
| zembed native | 50 | 505.48 | 674.37 | 135.96 | 59.5 |
| Copy Wasm | 1 | 10.23 | 15.58 | 2.35 | 53.4 |
| zembed Wasm | 1 | 16.57 | 25.85 | 8.14 | 59.4 |
| Copy Wasm | 10 | 110.15 | 152.21 | 19.17 | 55.5 |
| zembed Wasm | 10 | 131.96 | 172.17 | 39.30 | 61.4 |
| Copy Wasm | 50 | 432.60 | 553.59 | 75.31 | 63.8 |
| zembed Wasm | 50 | 535.16 | 686.38 | 157.95 | 65.9 |

The control used less median wall time and CPU in every resume row. For 50 jobs, zembed took
1.14 times the native control's median wall time and 1.24 times the Wasm control's.
Native and Wasm use different safety modes, allocators and call boundaries.

zembed retained 4,313 bytes per job against 4,098 for the control. Both database files occupied
245,760 bytes at 50 jobs. Native libraries measured 227,312 versus 201,952 bytes.
Wasm modules measured 17,250 versus 473 bytes, or 7,544 versus 345 bytes under gzip.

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
