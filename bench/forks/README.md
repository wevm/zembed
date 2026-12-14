# Private file publication benchmark

Run from the repository root on x86-64 Linux with Zig 0.17.1, libc, libm and `libsqlite3-dev`.
The build selects ReleaseSafe and strips both subjects. Override the archive with
`-Dsqlite=/absolute/path/to/libsqlite3.a` if it differs from Debian's default.

```sh
# Check the Debian archive, build both subjects and collect one series.
set -e
hash=8d84a79ef3faf1d199a21d7d52c70fef841fe8e3e883c95d0e62b64d81427e08
echo "$hash  /usr/lib/x86_64-linux-gnu/libsqlite3.a" | sha256sum -c -
out="$PWD/zig-out/forks"
# Keep large build artifacts outside the tree that tidy scans.
zig build --build-file bench/forks/build.zig --prefix "$out" --cache-dir "$out/cache"
zig build-exe -O ReleaseSafe bench/forks/run.zig -femit-bin=zig-out/fork-driver
taskset -c 2 timeout 120s zig-out/fork-driver "$out/bin" "$out/samples.csv" >"$out/metrics.txt"
python3 bench/forks/report.py <"$out/samples.csv" >"$out/results.md"
```

For Uphill, append the successful run's stdout to `UPHILL_METRICS`.
The [metrics](metrics.txt) name each subject (`zembed` or `sqlite`) and report
`forks-size` in bytes, including static code but excluding shared libraries.

## Workload and SQLite reference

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

## Results at `7c616a0`

The [samples](samples.csv) cover 126 processes on CPU 2 of a shared four-vCPU Linux
6.1.190+ orb with a 2.60 GHz Xeon. Debian `libsqlite3-dev` 3.46.1-7+deb13u2 supplied
the SQLite archive. No process failed.

The SDK won all six wall and CPU medians, three RSS medians and executable size.
At 50 sessions, warm publication took 7,392 ns against SQLite's 11,340 ns.
The SDK lost one RSS pair at that width, pair 13, by 16 KiB.

The [table](results.md) counts the lowest median per phase and width separately from
individual pair losses. Regenerate it with `python3 bench/forks/report.py < bench/forks/samples.csv`.
The report checks order, fleet sizes, repeat counts, positive measurements and stable binary sizes.
