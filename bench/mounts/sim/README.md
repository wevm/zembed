# Nanocode workspace simulations

The Rust mount and Nanocode's worker share a workspace store. The host wraps the private
worker in a [handoff](../../../adapters/nanocode/). Each transfer fences the previous
owner. The next runtime job opens a fresh worker without changes to Nanocode.

## Reproduce

Use Linux, GNU time, Zig 0.17.1 and Rust 1.100.1. Populate Cargo's registry cache for
`nanocode-sim` first. The script builds offline from a local Nanocode checkout at
`3bd6e6f9e1b4343e962145e738f57ea18c12ac04`. Supply a new scratch path outside both checkouts.

```sh
# From Zembed, archive the pin, build both binaries and compare their complete stdout.
python3 bench/mounts/sim/compare.py ../nano ../comparison
# Compare the same jobs with and without the handoff.
python3 bench/mounts/sim/cost.py ../comparison/mounted
# Pair guarded jobs with a separate build from e470039.
python3 bench/mounts/sim/cost.py ../comparison/mounted --before ../previous/mounted
```

The script keeps both binaries and four logs in the scratch directory. It adds the
[adapter](../../../adapters/nanocode/) and checks only to the archive. Each binary runs both
scenarios with `--seeds 0..16 --twice --verbose --jobs 1`. Mount markers go to stderr.

## Host duties

Bind the subtree to its own incarnation. Nanocode stores `/w/file` as `w/file`, while the
adapter strips `/w/`. The [bridge](mounts.rs) checks the guest request before adding the
extra prefix. Installation alone confers no grant. This host explicitly grants reads and
writes up to 65,536 bytes.

Keep the claim directory private. Run each authorized job to completion under its lock.
Never share clones or bypass the lock. Reopen SQLite without a manual gate claim.
The adapter checks the persisted head and restores the writer slot through `open_live`.

Within one process, retain `sqlite::Home` and call `close` before reopening the
same file. Dropping `home_gates` alone let SQLite stall in `findReusableFd` against
`unixIsSharingShmNode` during WAL close. The process cuts also use `sqlite::Home`.

## Observations

Both runs matched every upstream seed digest, trace and total. Counts below cover one pass.

- **Stack.** [Four mounted reads](stack.rs) followed each of 577 worker operations across
  175 restarts. The 2,308 reads and 80 final effects produced 4,776 gates. Stale replacement
  failed. The same handoff read B, then X after mount publication, then wrote Y.
  After SQLite reopened, replay returned A and X without new gates. A fresh read returned Y.
- **Crash.** Nanocode resumed 112 cuts. The [extra batch](crash.rs) ran after each seed's
  first recovery and cut its second append, 6 before commit and 10 after. The 50 reads and
  16 batches produced 148 gates. Each batch retained a prefix receipt and an unresolved intent.
  Takeover fenced the old owner. Reopening SQLite and retrying added zero commits or gates.

The crash probe reuses the seed's before or after choice. It does not replace the original
random commit index or exercise every crash subscenario through the adapter. `Dying` cuts
the in-memory workspace commit. SQLite closes normally in this scenario.

## Process ownership and loss

One process keeps a worker with B in its cache while a second process replaces B with
X through the SDK. The first process must reopen its worker exactly once, read X at
revision 3 and write Y at revision 4. The supervisor serializes access through pipes.

The [supervisor](compare.py) also kills three [publishers](loss.rs) with SIGKILL and
starts separate recovery processes. Each runtime wrote B at revision 2. Each SDK replacement
committed X at revision 3 in SQLite. Each retry used the original effect ID and revision.

| Cut | Recovery | Extra commits or gates on retry |
| --- | --- | ---: |
| After SDK success, before reply delivery | Replay X, then read X through the runtime | 0 |
| After gate receipt, with local claim persistence blocked | Block runtime until replay, then read X | 0 |
| After workspace commit, before gate receipt | Return `Uncertain` on retry and runtime entry | 0 |

Each confirmed case also issued a fresh SDK read and checked two new gates. The last
case requires external reconciliation despite the visible bytes. These cuts cover process
loss on a local filesystem. They do not model power loss or remote failover.

## Costs

GNU time measured one serial run per row on Linux x86-64, Intel Xeon 2.60 GHz. CPU sums user
and system time. Cargo used the unoptimized dev profile without debug info or incremental
builds. The simulator binary grew from 522,261,720 to 531,528,000 bytes.
The mounted simulator at `74e1c05` measured 530,002,160 bytes.

| Scenario | Checks | Wall s | CPU s | Peak KiB |
| --- | --- | ---: | ---: | ---: |
| Stack | Upstream | 17.72 | 18.06 | 251656 |
| Stack | With mount | 69.74 | 56.63 | 262164 |
| Crash | Upstream | 103.27 | 102.78 | 159236 |
| Crash | With mount | 102.68 | 101.72 | 166408 |

Both rows with mounts used more memory. Stack took longer. They add checks, SQLite syncs and full
journal scans to the original work. They do not measure equivalent runtime replacements.
The [direct store comparison](../nanocode/) measures edits separately with a local journal.

## Handoff costs

[Six pairs](cost.py) alternated order for each [workload](cost.rs) on two dev binaries.
Each process used `MemStore`, SQLite gates and 64-byte files. Times include startup, one
seed write and one warm read. RSS covers the whole process.

| Guarded median | Wall µs per job | CPU µs per job | Peak KiB |
| --- | ---: | ---: | ---: |
| 10,000 reads at `74e1c05` | 193.305 | 191.126 | 63682 |
| 10,000 reads with slice parsing and session reuse | 166.109 | 166.448 | 63002 |
| 64 SDK replacements and reads at `74e1c05` | 9950.743 | 6257.891 | 63806 |
| 64 SDK replacements and reads with both changes | 10227.140 | 6409.016 | 63906 |

Reads took less wall and CPU time in all six pairs. Median within-pair costs fell by
31.6 µs wall, 26.7 µs CPU and 680 KiB peak RSS. Replacement cycles took longer in four
pairs. Their median costs rose by 216 µs wall, 55 µs CPU and 26 KiB peak RSS.

Separate `Instant` probes in `Locked::open` at `74e1c05` averaged 3.9 µs for directory
open and lock, 34.8 µs for claim load and validation, and 97.9 µs for the gate check.
These means cover 10,000 warm reads. The paired binaries omit the probes.

Six more pairs at `e461a51` measured 55.3 µs unguarded versus 170.2 µs guarded.

## A local SQLite reader saves one queue round trip

Six alternating pairs compared the queued reader at `e470039` with [the private reader](../../../adapters/nanocode/src/sqlite.rs).
Both take the directory lock and validate the claim and current tip on each job. Both use
Nanocode's query, decoder and writer. The dev binary grew from 530,139,776 to 531,528,000 bytes.

| Guarded median | Wall µs per job | CPU µs per job | Peak KiB |
| --- | ---: | ---: | ---: |
| 10,000 reads, queued | 179.930 | 176.965 | 62632 |
| 10,000 reads, local | 123.684 | 122.943 | 62674 |
| 64 replacements and reads, queued | 10833.263 | 6630.867 | 63368 |
| 64 replacements and reads, local | 10500.389 | 6542.367 | 63758 |

Reads won all six pairs on wall and CPU time. Replacements won four. Median paired peak
RSS rose by 28 KiB for reads and 116 KiB for replacements. The cost probe measures process
exit without an explicit close. The recovery scenarios close before each clean restart.

Six separate pairs compared the same binary without ownership checks. Guarded reads took
121.483 µs versus 55.461 µs. Guarded replacements and reads took 11.412 ms versus 10.187 ms
with manual reopen. Neither shortcut protects against another writer.
