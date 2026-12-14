# Nanocode workspace simulations

The Rust mount and Nanocode's worker share a workspace store. The worker retains its cached
view after an external commit. Reopen it before reading changes from another writer.
Neither this comparison nor the adapter switches Nanocode's runtime.

## Reproduce

Use Linux, GNU time, Zig 0.17.1 and Rust 1.100.1. Populate Cargo's registry cache for
`nanocode-sim` first. The script builds offline from a local Nanocode checkout at
`3bd6e6f9e1b4343e962145e738f57ea18c12ac04`. Supply a new scratch path outside both checkouts.

```sh
# From Zembed, archive the pin, build both binaries and compare their complete stdout.
python3 bench/mounts/sim/compare.py ../nano ../comparison
```

The script keeps both binaries and four logs in the scratch directory. It adds the
[adapter](../../../adapters/nanocode/) and checks only to the archive. Each binary runs both
scenarios with `--seeds 0..16 --twice --verbose --jobs 1`. Mount markers go to stderr.

## Host duties

Bind the subtree to its own incarnation. Nanocode stores `/w/file` as `w/file`, while the
adapter strips `/w/`. The [bridge](mounts.rs) checks the guest request before adding the
extra prefix. Installation alone confers no grant. This host explicitly grants reads and
writes up to 65,536 bytes.

Keep the claim directory private. Serialize ownership changes with publication. After all
owners drop, reopen the SQLite `home_gates` session and check its persisted head before
claiming the sole writer slot again. Never substitute a new session for a missing one.

## Observations

Both runs matched every upstream seed digest, trace and total. Counts below cover one pass.

- **Stack.** [Four mounted reads](stack.rs) followed each of 577 worker operations across
  175 restarts. The 2,308 reads and 80 final effects produced 4,776 gates. Stale replacement
  failed. A worker cached B after the mount wrote X. A reopened worker read X and wrote Y.
  After SQLite reopened, replay returned A and X without new gates. A fresh read returned Y.
- **Crash.** Nanocode resumed 112 cuts. The [extra batch](crash.rs) ran after each seed's
  first recovery and cut its second append, 6 before commit and 10 after. The 50 reads and
  16 batches produced 148 gates. Each batch retained a prefix receipt and an unresolved intent.
  Takeover fenced the old owner. Reopening SQLite and retrying added zero commits or gates.

The crash probe reuses the seed's before or after choice. It does not replace the original
random commit index or exercise every crash subscenario through the adapter. `Dying` cuts
the in-memory workspace commit. SQLite closes normally. No process kill or power loss occurs.

## Costs

GNU time measured one serial run per row on Linux x86-64, Intel Xeon 2.60 GHz. CPU sums user
and system time. Cargo used the unoptimized dev profile without debug info or incremental
builds. The binary grew from 522,261,720 to 529,800,136 bytes.

| Scenario | Checks | Wall s | CPU s | Peak KiB |
| --- | --- | ---: | ---: | ---: |
| Stack | Upstream | 16.67 | 17.61 | 252108 |
| Stack | With mount | 69.44 | 56.67 | 261852 |
| Crash | Upstream | 98.98 | 98.77 | 159300 |
| Crash | With mount | 101.92 | 101.10 | 168664 |

Both rows with mounts cost more time and memory. They add checks, SQLite syncs and full
journal scans to the original work. They do not measure equivalent runtime replacements.
The [direct store comparison](../nanocode/) measures edits separately with a local journal.
