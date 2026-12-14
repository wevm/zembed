# One local transaction removes a durability barrier

Does a separate commit for immutable data help a one-byte replacement? This SQLite probe
holds the payload and index constant and varies the commit boundary. A second control
varies the transfer size. Neither experiment measures the SDK.

```text
One byte in an 8 MiB file                    Prepare + publish, p95
  [page] [leaf] [root] [head + witness]  ->  2,634 us
  [page + leaf + root] [head + witness]  ->  1,517 us
  [page + leaf + root + head + witness]  ->    977 us
Each pair of brackets marks a separate SQLite commit.
```

## Reproduce the comparison

Use the [fixture and encoding](immutable-blocks.md) and [adapter at 8c9d934](https://github.com/wevm/zembed/blob/8c9d9344b3def52b5dfe54dde8fbcd717cd0c966/specs/core/005-store/dst/sqlite.ts).
Use Node 26.13.1, SQLite 3.54.1, WAL and `synchronous=FULL`. The Linux x86-64 host used
one virtual Xeon core at 2.60 GHz and an ext4 virtual disk.

Start each trial on a fresh copy. Change one `A` to `B` in each of 256 pages. Start at
page 2,047 and advance by 809 modulo 2,048. Check the final bytes against a flat buffer.
Retain old objects and the last two comparison witnesses.

Rotate the first layout across five trials. Pool 1,280 samples per layout at SQLite's default
checkpoint interval. Use nearest ranks. Include the edit, index, hashes, a fixture receipt,
SQL and commit reply. Exclude the final checkpoint and close.

Repeat without automatic checkpoints. Count commit markers and divide WAL bytes after the
32-byte header by 256. Report the median across trials. These bytes measure log traffic,
not device writes or sync calls.

| Layout | Commits | Prepare + publish p50 / p95 / p99 (µs) | WAL (KiB/edit) | Reopen p50 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Separate 4 KiB writes | 4 | 765 / 2,634 / 4,615 | 61.51 | 27.0 |
| Stage then swap | 2 | 615 / 1,517 / 3,686 | 50.70 | 26.8 |
| One transaction | 1 | 413 / 977 / 3,502 | 50.70 | 27.4 |
| 128 KiB base with 4 KiB replacements | 1 | 412 / 976 / 3,064 | 47.92 | 18.2 |
| Rewrite 128 KiB | 1 | 940 / 2,123 / 9,541 | 166.44 | 12.9 |

Reopen four connections per trial after checkpoint and close. Include lookup, digest and count
checks and assembly of the file. The host cache stays warm. This excludes machine claims,
directory data and permissions. At most 13 observations determine each p99 tail.

## Vary the number of surviving pages

The separate and packed layouts each add 7,944 logical bytes per edit. Packs reduce block
reads from 2,113 to 385 but add 1 MiB to verification. Each leaf reads its base pack once.

For each group of 32 pages, replace the first N. Retain only reachable objects. Alternate
the two layouts for 14 pairs of fresh connections at each N. Count a win when the packed
reader finishes first. The ratio uses the median of paired times.

| N | 0 | 4 | 8 | 12 | 16 | 20 | 24 | 28 | 31 | 32 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Wins | 13 | 14 | 14 | 14 | 8 | 4 | 4 | 5 | 2 | 3 |
| Packed / separate | 0.45 | 0.49 | 0.55 | 0.61 | 0.99 | 1.10 | 1.24 | 1.25 | 1.44 | 1.06 |

At 31 changes the packed reader verifies 16,599,812 bytes against 8,473,348. At 32 both
select equivalent objects. Timing noise and reader branches still differ. Real splices need
explicit slice offsets. This sweep sets no universal threshold.

## Cut the writer and damage an unrelated page

For each single-transaction layout with 4 KiB changes, send `SIGKILL` after each insert,
the head update, the witness insert and commit before reply. Verify the whole file, receipt,
token, witness and object count after each cut.

Ten precommit cuts recovered `A` at token 1. Both postcommit cuts recovered `B` at token 2
with the matching receipt and witness. Refusing the witness insert rolled back all rows.
This assumes a surviving database, not power loss or rollback.

A one-byte read on separate pages took 0.52 ms at the median. It still succeeded after
zeroing an unrelated object. The full walk rejected that image. A claim needs the full walk.

## The SDK recovers the same edit across three hosts

The [SDK crash test](../../../../../tests/sdk/store.ts) runs separately from the timing probe.
Run `zig build test:crash` with Node 24, Cargo and SQLite. A Wasm owner seeds `A` at revision 2,
saves its observation outside SQLite and requests `A` to `B` on stream `review`, sequence 1.

| Wasm driver receives `SIGKILL` | Cuts | Zig reads on restore | Zig retries the edit |
| --- | ---: | --- | --- |
| Before and after the first block insert | 2 | `A` | Commits revision 3 |
| Before and after the head update, inside the transaction | 2 | `A` | Commits revision 3 |
| After commit, before reply | 1 | `B` | Recovers revision 3 |

In all five runs Rust restored revision 3, appended `C` and recovered the same receipt.
Wasm then retried the saved observation. The token and head stayed unchanged and the file
contained `BC`. Checking the current revision before the receipt broke the retry.

This test covers process loss with a surviving database. It does not simulate power loss,
recover JavaScript state or retry external effects.
