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

Within one process, retain the `Sqlite` handle and await `close` before reopening the
same file. Dropping `home_gates` alone let SQLite stall in `findReusableFd` against
`unixIsSharingShmNode` during WAL close. The process cuts use `home_gates` directly.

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

## Process loss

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
builds. The simulator binary grew from 522,261,720 to 529,972,512 bytes.

| Scenario | Checks | Wall s | CPU s | Peak KiB |
| --- | --- | ---: | ---: | ---: |
| Stack | Upstream | 17.82 | 18.87 | 248760 |
| Stack | With mount | 71.60 | 58.44 | 264052 |
| Crash | Upstream | 98.88 | 98.68 | 151456 |
| Crash | With mount | 100.35 | 99.68 | 167496 |

Both rows with mounts cost more time and memory. They add checks, SQLite syncs and full
journal scans to the original work. They do not measure equivalent runtime replacements.
The [direct store comparison](../nanocode/) measures edits separately with a local journal.

## Handoff costs

[Six pairs](cost.py) alternated order for each [workload](cost.rs) on the same dev binary.
Each process used `MemStore`, SQLite gates and 64-byte files. Times include startup, one
seed write and one warm read. RSS covers the whole process.

| Median | Wall µs per job | CPU µs per job | Peak KiB |
| --- | ---: | ---: | ---: |
| 10,000 reads without a guard | 57.126 | 57.009 | 62902 |
| 10,000 reads with a guard | 196.292 | 195.677 | 63214 |
| 64 SDK replacements and reads with manual reopen | 9983.186 | 6482.688 | 63538 |
| 64 SDK replacements and reads with handoff | 11505.641 | 7266.867 | 63856 |

Median within-pair costs rose by 136 µs and 448 KiB for reads and 1,412 µs and 376 KiB
for replacements. Even a cache hit locks the directory and checks the claim and gate head.
The unguarded baseline assumes no other writer.
