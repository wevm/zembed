# Shell CLI comparison

The [per-program tables at `7c616a0`](programs.md) compare bash, dash and patched psh.
The [script](serial-7c616a0.jsonl.gz) and [workspace](workspace-7c616a0.jsonl.gz) archives
include round zero, diagnostics and executable hashes. [Reproduce the run](../python/reproduce.md).

All 4,512 samples matched the driver checks. The probe led on median CPU, wall and RSS
for 27 serial workloads and three fleet widths. One pipeline took 0.473 ms wall against
dash at 1.643 ms. Dash occupied 129,736 bytes against 1,201,744 for the probe.

Run from the zembed root on Linux with Zig 0.17.1, GCC 14.2.0, static libc and Python 3.13.5.
The [probe](../../tools/shell_probe.zig) runs the SDK shell with its private filesystem.
The driver builds both C measurement parents before sampling.

## Live Nanocode workspace

```sh
# Compare nine scripts offline with Rust 1.100.1 and a clean ../nano at the pin below.
python3 bench/shell/live.py
```

The [driver](live.rs) uses script templates from `bin/nanocode-sim/src/workspacestack.rs`
at `3bd6e6f9e1b4343e962145e738f57ea18c12ac04`. Nanocode's `Shell` and the [Zig SDK](live.zig)
use separate `WorkspaceFs` instances over fresh `MemStore` stores. Both use `/w` without remaps.

Five scripts matched on exit, output and file bytes. The late `cargo build` also matched on
local effects. The driver checks literal commands with `psh-classify` and `nanocode_shell::has`.
It runs neither a Hand nor the full router. Zig returned `Unsupported` before any worker call.

| Script | Zig worker calls | Nanocode commits | Zig commits |
| --- | --- | ---: | ---: |
| Two reads | 2 reads | 0 | 0 |
| Input redirection through a pipe | 1 read | 0 | 0 |
| Append and read, existing or absent | 1 append, 1 read each | 2 each | 1 each |
| Two overwrites and a read | 3 reads, 2 replacements | 4 | 2 |
| Late unsupported command | None | 0 | 0 |
| Create with `>` | 1 read, `NotFound` | 2 | 0 |
| `ls /w` then `cat /w/.keep` | None, `Unsupported` | 0 | 0 |
| `rm -f /w/a.txt` | None, `Unsupported` | 1 | 0 |

The last three rows count as gaps. The check rejects unexpected differences and mutations on
refusal. Each worker checks the manifest revision before replacement under exclusive ownership.
Commit counts exclude setup. The pipe measures outcomes, not speed, journal replay or durability.

## Check the candidate

```sh
# Validate every case and print 89 Uphill lines without reference shells or Cargo.
zig build shell-probe -Doptimize=ReleaseSafe &&
python3 bench/shell/run.py --candidate-only --rounds 3 --metrics
```

Candidate runs use the default Uphill subject and write JSONL under `zig-out/shell-results`.
Use `--results PATH` to choose another directory and `--candidate PATH` to select another probe.
The driver pins itself to the highest CPU in its affinity mask.

## Compare four shells

The standalone psh workspace in `../nano-ref` resolves dependencies offline with rustc 1.100.1.
The comparison reads `psh` and writes samples in `../shell-results`.

```sh
# Build the pinned patched CLI from a clean checkout.
set -eu
test "$(git -C ../nano-ref rev-parse HEAD)" = 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
test -z "$(git -C ../nano-ref status --porcelain)"
export PATH=$HOME/.cargo/bin:$PATH SHIPPY_REMOTE_BUILD=0 SHIPPY_EXEC=local CARGO_BUILD_JOBS=2
out=$(realpath -m ../shell-results)
mkdir -p "$out"
export CARGO_HOME=$out/cargo CARGO_TARGET_DIR=$out/target TMPDIR=$out
cargo build --release --locked --offline -p psh --bin psh \
    --manifest-path ../nano-ref/crates/patches/psh/Cargo.toml
strip -o "$out/psh" "$out/target/release/psh"

# Build the stripped probe and rotate all four shells on CPU 3.
zig build shell-probe -Doptimize=ReleaseSafe
run=shell-$(date +%s)
taskset -c 3 python3 bench/shell/run.py --name "$run" --metrics > "$out/$run.metrics"
gzip -nc "$out/$run.jsonl" > bench/shell/matched.jsonl.gz
cp "$out/$run.metrics" bench/shell/matched.metrics
```

## Compare private workspace scripts

`--workspace` selects scripts from `bin/nanocode-sim/src/workspacestack.rs` at `3bd6e6f9`.
The driver checks `../nano` at the same pin if `../nano-ref` does not exist.

```sh
# Compare the built probe with psh, dash and bash in fresh directories.
run=workspace-$(date +%s)
taskset -c 3 python3 bench/shell/run.py --workspace --name "$run" \
    --candidate zig-out/bin/shell-probe > "../shell-results/$run.txt"
```

Relative names replace the simulation root. `cat` exposes truncation, append and recreation
after two `rm -f` calls. A nonempty `.keep` exposes the read in `ls .; cat .keep`.
The listing must include `a.txt` but omit `.keep`.

All shells must reject a dangling `&&` without printing the prefix. Only the probe runs
the `cargo build` control. It must return `Unsupported`, status 2 and empty stdout.
The table shows matching samples even on failure, but mismatches still block Uphill metrics.

### Private workspace results

All 1,696 [samples](workspace.jsonl.gz) matched, including 53 warmups. The run used CPU 3
on a 2.60 GHz Xeon under a 6 GiB memory limit. It compares private paths, not live mounts.

The table reports medians for one listing script over 31 rounds. Additional CPU divides
the paired difference between 50 scripts and one script by 49.

| Shell | Wall (µs) | CPU (µs) | Peak RSS (KiB) | Additional CPU (µs) | Binary (bytes) |
| --- | ---: | ---: | ---: | ---: | ---: |
| zembed | 486.4 | 441 | 1,160 | 6.18 | 817,360 |
| patched psh | 2,446.6 | 2,383 | 8,040 | 189.90 | 13,220,112 |
| dash | 2,340.8 | 2,277 | 2,048 | 1,521.59 | 129,736 |
| bash | 2,800.2 | 2,727 | 3,172 | 1,836.84 | 1,298,416 |

Dash has the smallest executable. The probe grew 5,888 bytes from `86db496`, which
rejected both listing and removal. Shell executable sizes exclude external programs.

## Read the metrics

The driver appends Uphill lines to `$UPHILL_METRICS` when set. `--metrics` prints those lines
instead of tables. Comparisons prefix each line with `zembed:`, `psh:`, `bash:` or `dash:`.

`shell-size` reports executable bytes. `shell-<case>-<n>-wall`, `-p95` and `-cpu` report median
wall time, nearest-rank p95 wall time and median CPU time in ms.
`-rss` reports median peak RSS in bytes.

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
shell-specific wording. A mismatch in any round, including warmup, leaves raw samples, suppresses
all metrics and exits 1.

## Results at `ff7c136`

All 2,816 [samples](matched.jsonl.gz) matched on CPU 3, including 88 warmups.
The [metrics](matched.metrics) put zembed below psh, bash and dash on all 22 groups for median
wall time, p95 wall time, median CPU time and median peak RSS.

The stripped probe spans 677,584 bytes against 13,220,224 for psh and 129,736 for dash.
Dash also beat the probe on the paired `lists` estimate: 3.93 versus 4.38 µs wall and
4.04 versus 4.53 µs CPU per extra script. These cases do not measure shell language coverage.
