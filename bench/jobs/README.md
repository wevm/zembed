# Job pipeline benchmark

## Cold cat pipelines

[Medians and counts](pairs.md) · [Raw samples and executable hashes](pairs.jsonl)

At `7c616a0`, zembed led all three CPU and wall medians. BusyBox won all three RSS rows.
At 64 KiB, wall took 0.315 ms for zembed, 0.487 ms for BusyBox and 1.987 ms for dash.
Dash plus GNU cat occupied fewer executable bytes than zembed.

Each program reads the same binary input from a memory file and writes another.
[Pair](pair.zig) launches two registered utility cats in one kernel job with a one-byte parent.
It has a fixed plan and ignores shell arguments. Dash and BusyBox sh parse commands and run two cats with `pipefail`.

The [launcher](../shell/measure.c) times fork through exit. Linux `wait4` counts CPU across reaped children and reports the largest individual peak RSS, not their sum.
Sizes count each executable once, without shared libraries. BusyBox includes unrelated applets.
The driver rejects stderr, nonzero status or any byte mismatch outside the timer.

CPU 2, Linux 6.1.190+ x86-64, 2.60 GHz Xeon, Python 3.13.5, GCC 14.2.0, Zig 0.17.1,
dash 0.5.12-12, coreutils 9.7-3 and BusyBox 1.36.1. Each program starts first ten times per input size.
Counts rank unrounded medians. Close results do not establish significance.

```sh
# Run from the repository root. Use dash with pipefail and static libc for the launcher.
set -e
mkdir -p zig-out
gcc -O2 -static -s bench/shell/measure.c -o zig-out/measure
ln -sf /bin/busybox zig-out/sh
zig build-exe -OReleaseSafe -fstrip --dep kernel --dep utility_jobs -Mroot=bench/jobs/pair.zig \
  -OReleaseSafe --dep kernel --dep utils -Mutility_jobs=src/utils/jobs.zig \
  -OReleaseSafe -Mkernel=src/kernel/root.zig -OReleaseSafe -Mutils=src/utils/root.zig \
  -femit-bin=zig-out/pair
taskset -c 2 python3 bench/jobs/pairs.py >bench/jobs/pairs.jsonl
python3 bench/jobs/pairs.py bench/jobs >bench/jobs/pairs.md
```

## Separate single-edge and memcpy controls

Run from the repository root on Linux with Zig 0.17.1 and `/proc/self/smaps_rollup`.
Pin every subject to the same CPU.

```sh
# Compile every subject in one executable and collect one run.
set -e
zig build-exe -O ReleaseSafe --dep kernel -Mroot=bench/jobs/main.zig \
  -Mkernel=src/kernel/root.zig -femit-bin=../jobs-ff --cache-dir ../jcache
env -u UPHILL_METRICS taskset -c 2 timeout 120s ../jobs-ff >../jobs-ff.csv 2>../jobs-ff.txt
```

The driver appends percentiles to `UPHILL_METRICS` when set. Otherwise it writes them to stderr.
Run `npx --yes uphill@0.0.14 check` from `bench/jobs` to validate the local category.

## What each sample measures

Each round rotates nine cases. Each case starts a fresh worker, opens 1, 10 or 50 sessions,
then runs them serially. All sessions and outputs stay live until the last result arrives.
No other worker runs at the same time.

Each session copies 65,536 bytes. Seed 123 generates the same source for every subject.
Sessions take windows 64 bytes apart. Each batch advances the generator before timing starts.

- **Job.** Open a `kernel.Job` with a `cat | cat` pipeline and wait for its stdout.
- **Pipe.** Open a Linux pipe. Alternate a 4,096-byte write and read 16 times in one process.
  This measures one edge without a shell, child processes or a scheduler.
- **Copy.** Use one `@memcpy` per session. Transfer time measures a local copy floor,
  not sustained DRAM bandwidth. Both controls allocate one output buffer per session.

Cold means the first batch. Warm means the third batch with fresh sessions in the same process.
The arena retains capacity across batches. The middle batch touches pages after arena consolidation.

Wall time covers setup and transfer together. Setup ends after the last open.
Transfer ends after the last output. Process CPU time covers both phases plus clock reads.
The timers exclude process launch, data generation, validation, RSS sampling and teardown.

RSS measures the worker's live resident bytes from `/proc/self/smaps_rollup`, not peak or delta.
It includes executable and arena pages but excludes Linux pipe buffers in kernel memory.
Output bytes count each result once. Errors count sessions whose output differs from the input.

Any mismatch fails the run. A failed operation, nonzero exit, truncation or stderr stops the worker.
The driver emits percentiles only on success. Each group has 41 samples.
Nearest ranks 21 and 39 yield p50 and p95 independently for each field.

## Full continuations still cost more than a pipe

The primary comparison keeps `main.zig` byte-identical at `e470039` and `314896f`
(SHA-256 prefix `590e96ede4c8f0b7`). Each job clears three 65,536-byte continuations.
At 50 sessions that costs 9,830,400 bytes of writes beyond the input copy.

The table reports wall p50 in microseconds on CPU 2 of a four-vCPU Linux 6.1.190+ Xeon orb.
Each cell lists Job, Linux pipe and direct copy in that order.
All five series returned 65,536 correct bytes per session across 3,690 batches.

| Sessions | [Full](full.csv) | [Utility](utility.csv) | [Declared parent](declared.csv) |
| --- | ---: | ---: | ---: |
| Cold 1 | 78.4 / 31.9 / 19.8 | 49.1 / 31.9 / 19.9 | 31.1 / 31.6 / 19.8 |
| Cold 10 | 838.9 / 304.6 / 185.1 | 454.6 / 296.7 / 193.0 | 280.7 / 304.7 / 189.2 |
| Cold 50 | 5384.6 / 1926.0 / 1038.5 | 2855.5 / 1702.3 / 1038.5 | 1549.9 / 1625.7 / 1034.2 |
| Warm 1 | 7.6 / 12.0 / 3.1 | 5.9 / 11.9 / 3.1 | 4.9 / 11.8 / 3.1 |
| Warm 10 | 119.4 / 121.1 / 30.8 | 73.2 / 123.2 / 32.5 | 46.5 / 122.6 / 31.4 |
| Warm 50 | 1540.8 / 726.3 / 254.5 | 600.3 / 743.1 / 265.4 | 286.6 / 723.1 / 260.7 |

Utility replaces only the child registration with the SDK's `jobs.program("cat")`.
It keeps the full parent. Declared also sets the benchmark parent's `state_bytes` to one.
Neither series measures SDK startup or the host's final result copy.

Each loss count compares 246 pairs by phase, width and round. Every Job series lost
all RSS pairs to both controls. Warm 50 reports Job wall p95, CPU p50 and live RSS p50.

| Series | Pipe losses, wall / CPU | Copy losses, wall / CPU | Wall p95 | CPU p50 | RSS bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Full base](full-base.csv) | 244 / 244 | 246 / 246 | 2888 µs | 2638 µs | 26,656,768 |
| Full | 181 / 181 | 245 / 245 | 2025 µs | 1542 µs | 14,917,632 |
| [Utility base](utility-base.csv) | 243 / 243 | 246 / 246 | 3446 µs | 2980 µs | 27,615,232 |
| Utility | 128 / 128 | 244 / 244 | 1049 µs | 602 µs | 8,548,352 |
| Declared parent | 39 / 42 | 233 / 234 | 367 µs | 287 µs | 5,271,552 |

The declared parent lost all three cold p95 comparisons to Linux despite lower medians.
The direct copy remains faster at every median. Its warm 50 median was 261 µs against
287 µs with the declared parent. Both controls retain the allocator's safe-build fill.

## Reproduce the utility comparison

Use the same command for each revision, without the declared variant at `e470039`.
The driver changes only the registrations. The controls, source windows and timers stay fixed.

```sh
# Build the shipping utility and a separate explicit parent bound.
set -e
sed 's/\.{ .name = "cat", .run = cat }/@import("utility_jobs").program("cat")/' \
  bench/jobs/main.zig > ../utility.zig
sed 's/\.run = pipeline }/.run = pipeline, .state_bytes = 1 }/' ../utility.zig > ../declared.zig
for driver in utility declared; do
  zig build-exe -O ReleaseSafe --dep kernel --dep utility_jobs -Mroot=../$driver.zig \
    -O ReleaseSafe --dep kernel --dep utils -Mutility_jobs=src/utils/jobs.zig \
    -O ReleaseSafe -Mkernel=src/kernel/root.zig -O ReleaseSafe -Mutils=src/utils/root.zig \
    -femit-bin=../$driver
  env -u UPHILL_METRICS taskset -c 2 ../$driver >../$driver.csv 2>../$driver.txt
done
```

Native jobs borrow immutable spans inside their own stdin copy. Mixed writes materialize
the unread prefix in the ring. Portable jobs and Wasm use the ring throughout.
The closed recovery registry keeps its existing checkpoint encoding.

```sh
# Check mixed spans, slot reuse, one-byte pipes, cancellation, limits and portable resume.
zig run --dep kernel -Mroot=bench/jobs/check.zig -Mkernel=src/kernel/root.zig
zig run --dep kernel --dep utility_jobs -Mroot=bench/jobs/cat.zig \
  --dep kernel --dep utils -Mutility_jobs=src/utils/jobs.zig \
  -Mkernel=src/kernel/root.zig -Mutils=src/utils/root.zig
```

## Results at `ff7c136`

The [samples](samples.csv) cover 738 batches without errors on CPU 2 of a shared
four-vCPU Linux 6.1.190+ orb with a 2.60 GHz Xeon. The [metrics](metrics.txt) use
`jobs-{wall,setup,transfer,cpu,rss,bytes,errors}-p{50,95}` with labels
`{cold,warm}-{1,10,50}`. Times use nanoseconds. RSS and output use bytes.

| 50 warm sessions | Wall p50 | Wall p95 | CPU p50 | Live RSS p50 |
| --- | ---: | ---: | ---: | ---: |
| Job | 2.349 ms | 2.598 ms | 2.335 ms | 26,574,848 bytes |
| Linux pipe | 0.700 ms | 0.826 ms | 0.701 ms | 4,268,032 bytes |
| Direct copy | 0.241 ms | 0.283 ms | 0.242 ms | 4,268,032 bytes |

Match batches by round, phase and width. Job lost 245 of 246 wall comparisons to pipe
and all 246 to direct copy. Both controls used less CPU and live RSS in every comparison.

The job copies finite input and clears each active continuation. The controls do neither.
They measure transport costs, not a replacement command engine. No row measures a durable restart.

## Earlier allocator comparison

CPU 3 hosted the separate [before](before.csv) and
[after](https://github.com/wevm/zembed/blob/ff7c136/bench/jobs/samples.csv) series.
The former used the kernel from `7ad511c`. These SHA-256 prefixes identify the inputs:

- **Driver.** `main.zig` at `590e96ede4c8f0b7`.
- **Kernel.** `src/kernel/root.zig` at `0feffc28f05f20f4` then `c881ccc93517d91e`.
- **Pipe.** `src/kernel/pipe.zig` at `77bd7d6df5fb4650`.

ReleaseSafe filled 4,273,600 bytes per Job with `0xaa`. Raw allocation and explicit initialization
leave unused pages untouched. At 50 warm sessions, median setup fell from 26.78 ms to 0.69 ms.
Both runs produced 738 batches each with no output errors.

| 50 warm sessions | Wall p50 | CPU p50 | Live RSS p50 |
| --- | ---: | ---: | ---: |
| Job before | 30.249 ms | 30.252 ms | 214,642,688 bytes |
| Job after | 2.177 ms | 2.179 ms | 26,583,040 bytes |
| Linux pipe | 0.738 ms | 0.739 ms | 4,276,224 bytes |
| Direct copy | 0.274 ms | 0.275 ms | 4,276,224 bytes |
