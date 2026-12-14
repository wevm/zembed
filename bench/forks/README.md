# Private file publication benchmark

Run from the repository root on x86-64 Linux with Zig 0.17.1, libc, libm and `libsqlite3-dev`.
The build selects ReleaseSafe and strips both subjects. Override the archive with
`-Dsqlite=/absolute/path/to/libsqlite3.a` if it differs from Debian's default.

```sh
# Build both subjects and the runner outside the checkout, then collect one series.
set -e
out="$PWD/../forks-ff"
cache="$PWD/../fcache"
zig build --build-file bench/forks/build.zig --cache-dir "$cache" --prefix "$out"
zig build-exe -O ReleaseSafe bench/forks/run.zig --cache-dir "$cache" -femit-bin=../fork-driver
taskset -c 2 timeout 120s ../fork-driver "$out/bin" "$out/samples.csv" >"$out/metrics.txt"
```

For Uphill, append the successful run's stdout to `UPHILL_METRICS`.
The [metrics](metrics.txt) name each subject (`zembed` or `sqlite`) and report
`forks-size` in bytes, including static code but excluding shared libraries.

## Workload and control

Each session alternates two 4,096-byte values. The SDK forks, replaces `/work/log`,
reviews one diff and applies it. SQLite uses one in-memory database per session,
prepared statements, a temporary row and a revision check inside a transaction.

Both drivers check the unchanged parent, old and new review values, and final parent.
SQLite assumes one path and needs no SDK access checks. Neither driver measures
conflicts, contention, disk durability or recovery.

Cold time covers fleet allocation, initialization and one publication per session.
It excludes process launch and final teardown. Warm time divides 64 serial passes by
the publication count, rounding down to nanoseconds. It does not measure individual tails.

The runner alternates process order across 21 pairs per width. Ranks 11 and 20 give p50
and p95 for `forks-{cold,cold-cpu,warm,warm-cpu,rss}-{1,10,50}-p{50,95}`.
Times use wall and process CPU nanoseconds. RSS converts `/proc/self/status` peak `VmHWM`
from KiB to bytes before teardown.

## Results at `ff7c136`

The [samples](samples.csv) cover 126 processes on CPU 2 of a shared four-vCPU Linux
6.1.190+ orb with a 2.60 GHz Xeon. Debian `libsqlite3-dev` 3.46.1-7+deb13u2 supplied
the SQLite archive. No process failed.

| 50 sessions | Cold wall p50 | Warm wall p50 | Warm CPU p50 | Peak RSS p50 | Executable |
| --- | ---: | ---: | ---: | ---: | ---: |
| SDK | 4.485 ms | 6,995 ns | 6,934 ns | 12,238,848 B | 418,976 B |
| SQLite | 9.355 ms | 10,946 ns | 10,904 ns | 12,718,080 B | 1,699,192 B |

The SDK lost one cold wall comparison (one session, pair 17) and one warm wall comparison
(ten sessions, pair 7). It lost no CPU or peak RSS comparison in 63 pairs.
These results compare controls at one revision, not changes from main.
