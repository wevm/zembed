# Shell CLI comparison

Run from `zembed/bench/shell` in this Linux orb. These commands use rustc 1.100.1,
GCC 14.2.0 and Python 3.13.5. The standalone psh workspace resolves dependencies offline.

```sh
# Build the pinned patched CLI and a small static measurement parent.
set -eu
test "$(git -C ../../../nano rev-parse HEAD)" = 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
export PATH=$HOME/.cargo/bin:$PATH SHIPPY_REMOTE_BUILD=0 SHIPPY_EXEC=local CARGO_BUILD_JOBS=2
out=$(realpath -m ../../../shell-results)
mkdir -p "$out"
export CARGO_HOME=$out/cargo CARGO_TARGET_DIR=$out/target TMPDIR=$out
cargo build --release --locked --offline -p psh --bin psh \
    --manifest-path ../../../nano/crates/patches/psh/Cargo.toml
strip -o "$out/psh" "$out/target/release/psh"
cc -Wall -Wextra -static -O2 measure.c -o "$out/measure"
cc -Wall -Wextra -static -O2 fleet.c -o "$out/fleet"
```

```sh
# Build the stripped driver from the same checkout. Each run records raw samples.
(cd ../.. && zig build shell-probe -Doptimize=ReleaseSafe)
UPHILL_METRICS=$out/matched.metrics python3 run.py --candidate ../../zig-out/bin/shell-probe
```

The driver appends Uphill lines to `$UPHILL_METRICS` when set. `--metrics` prints those lines
instead of tables. Each subject reports binary bytes and median wall time, CPU time and peak RSS
for each case and session length. A mismatch suppresses that group's timings and RSS.

The first JSON line records scripts, expectations, executable hashes and sizes, and system bounds.
Sizes omit shared libraries. Use a stripped release candidate for size comparisons.
Round zero warms caches. Each of 31 further rounds rotates shell order on one CPU.

Cold means one new `-c` process with warm OS caches. Sessions contain 1, 10 or 50 copies
of one script separated by newlines. Syntax errors run once. The second table estimates
warm cost from the median paired difference `(time50 - time1) / 49`.

That difference includes parsing and can fall below zero from noise.
It does not measure independent submissions, a resident API or psh's `--warm` protocol.
The standalone psh CLI includes its engine thread and OS host, not nanocode's embedded mode.

The `fleet` case releases 1, 10 or 50 processes together on one CPU. Each runs the
numeric sort pipeline once. Wall time spans gate release through last exit, excluding fork.
CPU sums child usage. RSS reports the largest child peak, not aggregate memory.
Each process has a separate stdout pipe. Every output and status must match.

The parent measures monotonic time from fork through wait and child CPU and peak RSS via `wait4`.
RSS includes a small fork-parent floor. No sample includes Python setup or output verification.
Each invocation starts in a fresh private directory.

The file script writes, appends and runs `cat note` on every repetition. Only stdout exposes
the file contents. The driver never opens `note`. Wall time includes any external `cat` process
the shell starts. The shell may use its own virtual filesystem.

The driver checks stdout bytes, exit status and stderr presence. It retains diagnostics but permits
shell-specific wording. Mismatches stay in the raw data and leave the timing summary.
Any measured mismatch sets driver status 1.
