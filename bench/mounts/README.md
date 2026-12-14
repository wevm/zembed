# Mount admission microbenchmark

For real reads and writes, compare the [mounted adapter with direct Nanocode](nanocode/results.md).
The admission guard below isolates overhead. Neither build ranks as a competing filesystem.

The [Nanocode simulations](sim/) exercise the worker, the shared store and the SQLite journal.

Compare one in-memory worker with and without `src/mount/root.zig`'s `check` before each operation.
The [table](results.md) shows p50/p95 wall and CPU in **µs per cold process** or **ns per warm
operation**, peak RSS in KiB and artifact bytes. Each pair uses nearest ranks 15 and 29 of 30.

## Costs on this run

The guard added 15.07, 15.01 and 14.35 ns to native median warm CPU per operation at 1, 10 and
50 sessions. Wasm added 24.21, 25.05 and 24.25 ns. Native grew 1,152 bytes and wasm grew 852 bytes.

The native median peak grew 4 KiB. Warm Node peaks fell by 1,852 to 1,952 KiB despite the larger
module. Process peaks include V8 and do not isolate guard memory. Scheduling noise dwarfed small
cold differences. For example, direct native cold wall p95 at one session reached 19.54 ms.

## Reproduce on Linux x86-64

```sh
# From the zembed root, build the workers and collect all 720 fresh processes serially.
cd bench/mounts
sh build.sh
taskset -c 3 .zig-cache/sample > samples.csv
python3 report.py < samples.csv > results.md
python3 report.py --uphill < samples.csv > uphill.txt
```

The [raw samples](samples.csv) include the trial number, batch operation count, checksum and totals.
The [Uphill inputs](uphill.txt) use `direct` and `guard` subjects, **batch ms** and bytes.
For a live run, replace `> uphill.txt` with `>> "$UPHILL_METRICS"` after fresh sampling.

## Controls

- **Work.** One process cycles through 1, 10 or 50 independent session records in order.
  Each cycle replaces 32 bytes, appends another 32 and reads 64. Each operation returns the file.
  Both builds compare every response with the input prefix and report the final byte sum.
- **Inputs.** Session `i` uses `/w/f00` through `/w/f49` and bytes `i` through `i+63`.
  Rights equal 3. The limit is 64 bytes. Replace supplies the current revision, initially 1.
  Append and read omit it. Read supplies no input bytes.
- **Cold.** One cycle per session. Wall spans spawn through wait. CPU sums child user and system
  time from `wait4`. Node startup, wasm compilation, output and exit count. No cache flush.
- **Warm.** One batch primes the worker. The next runs 600,000 operations total, not per session.
  Use process CPU and monotonic elapsed time inside the child. Node calls wasm once per batch.
  Percentiles describe batch averages, not individual requests.
- **Memory.** Linux `wait4` reports peak RSS over the entire child, including warmup and Node.
  All builds reserve 50 slots. Size counts the stripped executable or optimized module alone.
- **Order.** Each trial alternates which worker runs first. The runner checks the sum against
  `cycles × (63 × sessions + sessions × (sessions - 1) / 2)` for cycles per session.

## Scope

The orb exposed four KVM vCPUs on an Intel Xeon at 2.60 GHz, Linux 6.1.190+.
CPU 3 shared a core with CPU 2. Other builds ran during sampling. Keep all outliers.
This run used Zig 0.17.1, Node 26.13.1 and Binaryen 133.

`build.sh` uses stripped ReleaseSafe native and stripped ReleaseSmall wasm with `wasm-opt -Oz`.
The mount root SHA-256 was `49c86b5e353d5587861d13a04b2d5277a0b4d7e3d54468bfcd6cd38a1e5a1e9e`.

`perf stat -e cycles,instructions true` found no `perf` executable. Direct `perf_event_open`
calls for user cycles and instructions returned `ENOENT`. The guest exposed no CPU PMU.
No hardware counter estimates substitute for those events.

The compiler may specialize fixed sizes and paths. These successful calls omit denials, longer
paths, filesystem and journal work, transports, concurrency and per-operation wasm crossings.
No result measures an end-to-end session or the size of a shipped product.
