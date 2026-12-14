# Private and mounted lists match the captured workspace

At `bbf3237`, the ReleaseSafe probe matched all 116 local scripts on both `/work` and `/w`.
Both modes refused all 34 Hand calls before any effect. The replay used trial one from
`results/replay.jsonl` in the archive below and compared exit, both streams and all five files.
The mounted probe uses a memory worker. This comparison covers neither crash recovery nor timing.

## The baseline missed 104 mounted scripts

At `445d3b5930a00ed067e9681adbeb94fe53bc4cc9`, the private shell matched all 116 local
scripts from Nanocode's `workspace_stack`. The mount matched 12. Both shells refused all
34 late `cargo build` variants without output, file changes or worker calls.

## Reproduce from the Zembed root

Use Linux x86-64, Zig 0.17.1, Rust 1.100.1, GCC with static libc, GNU time and Python 3.13.5.
Keep a clean sibling `../nano` at `3bd6e6f9e1b4343e962145e738f57ea18c12ac04`.
The drivers build offline with Nanocode's vendored crates and patch table.

```sh
# Build the narrow Cargo workspaces and the SDK probe, then run serially on one CPU.
set -eu
export SHIPPY_REMOTE_BUILD=0 SHIPPY_EXEC=local
router=$(python3 bench/shell/router/build.py)
python3 bench/shell/stack/build.py
python3 bench/shell/gates/build.py
out=$(mktemp -d ../shell-gates/results.XXXXXX)
echo "$out"
/usr/bin/time -f '%e %U %S %M' taskset -c 3 "$router"
/usr/bin/time -f '%e %U %S %M' taskset -c 3 .zig-cache/workspace-stack/target/debug/workspace-stack
taskset -c 3 python3 bench/shell/stack/capture.py "$out"
taskset -c 3 python3 bench/shell/gates/compare.py 15 "$out/private.jsonl" 1 10 50
# This command returns 1 on any mismatch, including the mounted gaps below.
taskset -c 3 python3 bench/shell/gates/replay.py "$out" 5
```

The [raw results](results.tar.gz) include both judges, source, pre-call files, tool replies,
all samples and `unresolved.jsonl`. Each unresolved row includes its seed, operation, exact
script and the three outcomes from trial one. Trial zero warms the drivers.

## The router simulation contains no Bash calls

Both upstream judges passed seeds 0 through 15 twice. They exercised Nanocode only.
The drivers include the original scenarios without edits to Nanocode's runtime.
The table measures one development build run per scenario, including both passes.

| Judge | Wall s | User + system s | Peak KiB | First pass |
| --- | ---: | ---: | ---: | --- |
| `hand_router` | 0.15 | 0.14 | 12,652 | 706 calls, 438 refused, 247 done, 21 uncertain |
| `workspace_stack` | 11.86 | 11.84 | 203,260 | 577 operations, 175 restarts, 30 crash injections |

The router judge uses explicit targets. A separate trace build instruments only the scenario
driver. Its seed digests and statistics match the uninstrumented stack judge. Each pass
produced the same scripts and tool replies: 40 direct, 42 explicit workspace, 34 automatic
workspace and 34 automatic Hand calls.

The [classifier](../router/main.rs) runs `nanocode_hands::decide` with offline shell names
plus Python. It also checks what automatic routing would choose for direct and explicit calls.
Zembed's `sh.inspect` reports local support, never a Hand. No driver runs a host shell fallback.

## Mounted execution fails 104 local calls

[Replay](replay.py) recreates the model's files before each call. The reference runs
Nanocode Shell with Python on WorkspaceFs over MemStore. Its exit and streams must match the
captured Bash reply. The candidate must match these and all five file paths, including absence.

The private arm maps `/w` to `/work` in these templates. The mounted arm keeps `/w` and
uses a single-owner SDK worker with revision checks over a separate private volume.
Each dispatch starts fresh. No replay measures router recovery, concurrent workers or IPC.

| Mounted outcome | Calls | Observation |
| --- | ---: | --- |
| Match | 12 | None invoked Python. |
| Denied | 63 | Each contained `rm -f`, including 20 with `ls`. |
| Unsupported | 14 | Each contained `ls /w` without `rm`. |
| NotFound | 11 | Replacement requires an existing revision. |
| PermissionError | 16 | Eight exited zero. Seven of those left different files. |

Ten divergent lists changed files. Seed 0, operation 24 left `a.txt` absent but appended `c`
to `b.txt` and exited zero. A missing destination lacks a revision for a fenced replacement.
The comparison never converts that failure into an unconditional write.

Of the 34 Hand refusals, the mounted arm returned 20 `Denied` and 14 `Unsupported`.
The private arm returned 34 `Unsupported`. The comparison checks local nonexecution, not
equality with the Hand's refusal text.

## Fresh processes favor Zembed, marginal Python CPU favors Nanocode

The [measurement parent](../measure.c) times fork through wait, sums user and system CPU,
and reads child peak RSS. Each cell shows median wall ms, CPU ms and peak KiB.
Five rounds rotate the arms on CPU 3. Only matching local outcomes enter the timing table.

| Stack scripts per round | Zembed | Nanocode |
| --- | --- | --- |
| 61 private without Python | 0.449 / 0.409 / 1,428 | 3.385 / 3.330 / 15,488 |
| 55 private with Python | 1.526 / 1.480 / 4,584 | 27.004 / 26.854 / 30,220 |
| 12 mounted matches | 0.577 / 0.537 / 1,768 | 3.264 / 3.202 / 14,064 |

Times include startup, file setup, different stores, execution, snapshots and exit.
Zembed also runs inspection. The Nanocode classifier runs outside the timer.
These release probes do not measure a replacement for the entire simulation.

The [private lists](compare.py) omit inspection and snapshots. All seven workloads matched
at 1, 10 and 50 repetitions, across 630 samples and 42 warmups. Each cell below shows
median wall ms at those three counts over 15 alternating rounds.

| Script | Zembed | Nanocode |
| --- | --- | --- |
| Scalar | 1.444 / 9.621 / 45.797 | 26.877 / 32.637 / 58.739 |
| Write, Python append, read | 1.551 / 9.806 / 46.864 | 27.738 / 35.710 / 72.336 |

One scalar took 1.399 versus 26.749 ms CPU and 4,460 versus 28,640 KiB peak RSS.
Median paired CPU growth from 1 to 50 divided by 49 was 905 versus 645 µs per extra scalar.
This estimates marginal process cost, not warm-session latency.
