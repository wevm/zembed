# Job pipeline benchmark

Run from the repository root on Linux with Zig 0.17.1. Pick one idle CPU for every subject.

```sh
# Compile every subject in one executable and collect one run.
zig build-exe -O ReleaseSafe --dep kernel -Mroot=bench/jobs/main.zig \
  -Mkernel=src/kernel/root.zig -femit-bin=bench/jobs/sample
taskset -c 3 timeout 120s bench/jobs/sample >bench/jobs/samples.csv 2>bench/jobs/metrics.txt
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

## Sample provenance

Both samples ran separately on CPU 3 of a four-vCPU Linux 6.1.190+ orb with an Intel Xeon at 2.60 GHz.
The same driver measured [before.csv](before.csv) with the kernel from `7ad511c` and
[samples.csv](samples.csv) with the revised allocator path. These SHA-256 prefixes identify the inputs:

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

The job still copies finite input and clears each active continuation. The controls do neither.
They measure transport costs, not a replacement command engine. No row measures a durable restart.
