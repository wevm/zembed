# One file costs less without a second tree

How much does a reviewed replacement cost when the owner keeps several sessions open?
Compare one private file per SDK session with one private SQLite database per session.

```text
Seed 4 KiB of A     Private edit       Review       Decision          Check

SDK volume -------> fork, write B ---> diff A,B --> apply ----------> B
SQLite parent ----> BEGIN, temp row -> read A,B --> CAS, COMMIT ----> B
                                         |
                              parent still holds A

SDK before: stage a second volume. SDK after: reserve one write.
```

## Compare the same successful publication

The [driver](../../../../../bench/forks/main.zig) alternates two fixed 4,096-byte buffers.
It checks the unchanged parent, both review values and the new parent, including lengths.
The SDK also checks the path and rejects a second entry. Both paths release the private
edit and review each round.

The [SQLite control](../../../../../bench/forks/sqlite.zig) prepares statements once.
It stages the revision and both values in a temporary row. A conditional update checks
the revision, and the driver requires exactly one changed row. A planted substitution of
the old buffer for the replacement failed with `error: Content` and exit 1.

The control fixes one implicit path and reads blobs in place. It implements neither SDK
access checks nor a review that survives the transaction. No run tests contention, a
rejected publication, a second file, disk durability or JavaScript.

## Evidence

Each cell reports p50 / p95 in µs except peak RSS in KiB. Cold time covers the whole fleet
from allocation through one publication per session. It excludes process launch and final
teardown. Warm time covers one publication as a batch mean, not an individual tail latency.

| Sessions | Driver | Cold wall | Cold CPU | Warm wall | Warm CPU | Peak RSS |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | SDK | 144 / 164 | 148 / 168 | 7.54 / 10.72 | 7.55 / 8.98 | 2192 / 2224 |
| 1 | SQLite | 350 / 403 | 357 / 407 | 20.93 / 21.66 | 20.69 / 21.67 | 3712 / 3756 |
| 10 | SDK | 725 / 863 | 729 / 826 | 6.79 / 7.01 | 6.79 / 7.01 | 4032 / 4056 |
| 10 | SQLite | 1595 / 1734 | 1600 / 1738 | 8.51 / 8.73 | 8.51 / 8.72 | 5272 / 5328 |
| 50 | SDK | 3250 / 4138 | 3255 / 4142 | 6.64 / 6.78 | 6.62 / 6.78 | 11920 / 11964 |
| 50 | SQLite | 6783 / 7756 | 6788 / 7761 | 11.66 / 12.10 | 11.64 / 12.08 | 12424 / 12476 |

The [runner](../../../../../bench/forks/run.zig) alternates driver order across 21 fresh
process pairs per size on one virtual CPU. It visits sessions in sequence for 64 warm
passes. Take ranks 11 and 20 across processes. Linux `VmHWM` measures the whole process
before teardown. CPU time uses the process clock.

The SDK lost zero of 63 pairs on each reported measure in the [second series](samples.csv).
The stripped executables occupy 409,632 bytes for the SDK and 1,699,192 bytes for SQLite.
Sizes include the driver and static SQLite archive code but exclude shared system libraries.

### Heap sort reduces code size

Heap sort for unique paths cut the filesystem Wasm from 33,463 to 25,901 bytes.
The original module without forks occupied 17,999 bytes. The native SDK driver now
occupies 386,976 bytes. The [third series](heap.csv) uses `fork.zig` at `4111b1f8c887`.

At 50 sessions, median warm wall time reached 5.61 µs against SQLite's 10.52 µs.
CPU time reached 5.56 versus 10.30 µs. Peak RSS reached 11,912 versus 12,412 KiB.
The SDK again lost no pairs across the five measures. One path cannot measure sort speed.
The [Uphill inputs](uphill.txt) use nanoseconds and bytes.

### The earlier SDK lost every warm pair

The [first series](before.csv) used a second volume even for one replacement. The SDK
lost all 63 warm wall comparisons and 41 cold comparisons. The new path costs 384 more
executable bytes. Compare medians across series with care. The SQLite control moved too.

| Sessions | SDK cold µs | SDK warm µs | SQLite warm µs |
| ---: | ---: | ---: | ---: |
| 1 | 174 → 144 | 36.79 → 7.54 | 16.63 → 20.93 |
| 10 | 1429 → 725 | 27.95 → 6.79 | 6.82 → 8.51 |
| 50 | 9760 → 3250 | 28.50 → 6.64 | 11.92 → 11.66 |

### Repeat the comparison

The orb ran Linux x86-64 on a virtual Xeon at 2.60 GHz. `perf_event_open` returned
`ENOENT` for cycles, instructions and cache misses. The guest exposed no CPU PMU.
The results describe this shared host only.

Both Zig drivers use 0.17.1 ReleaseSafe and libc allocation. The control links Debian
`libsqlite3-dev` 3.46.1-7+deb13u2, based on
[SQLite 3.46.1](https://sqlite.org/releaselog/3_46_1.html).
The SDK tree starts at `c36c110a4ab06bb71b5c26a18fbb6b0d2a716319` plus the fork changes.
SHA-256 prefixes for `src/files/fork.zig` were `6b58d8cc5bcb` and `323c5764afbe`.

```sh
# Run from the checkout root. Keep both caches and outputs outside the checkout.
out="$PWD/../forkbins"
cache="$PWD/../forkcache"
zig build --build-file bench/forks/build.zig --cache-dir "$cache" --prefix "$out" -j2
zig build-exe bench/forks/run.zig --cache-dir "$cache" -femit-bin="$out/run"
taskset -c 3 "$out/run" "$out/bin" "$out/samples.csv" > "$out/uphill.txt"
```

Pass `-Dsqlite=/absolute/path/to/libsqlite3.a` to override the Debian x86-64 archive.
Select an available CPU instead of 3 on smaller machines. On a host with hardware events,
run `perf stat -e cycles,instructions,cache-misses` before each driver command, for example
`"$out/bin/zembed" 50`. That separate measurement includes process launch and teardown.
