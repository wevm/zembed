# Utility jobs

## Fresh processes

[Results](results.md) compare all 87 direct jobs with host commands and 66 with BusyBox.
Zembed won 45 CPU comparisons, lost 20 and tied one. It won 61 peak RSS comparisons and lost five.
Startup dominates short calls. These numbers describe whole commands, not filter throughput.

The [baseline](baseline.csv) won 18 CPU comparisons and one peak RSS comparison against BusyBox.
Both runs use the same static launcher. Run `python3 bench/utils/report.py < bench/utils/baseline.csv`
to inspect the original medians.

[Raw samples](programs.csv) cover the union of `utility_jobs.names` and `utils.names` at
`7c616a0` with the kernel storage changes here. The driver runs a fresh job for each direct name.
It serves file requests in an isolated fixture directory and uses the monotonic clock.

The other 18 names call `utils.run` with explicit grants. The host commits edits to real files.
Six rows compare supplied facts or command paths with host discovery. The report excludes
those unequal tasks from win counts. The warm psh calls and copy controls below stay separate.

### Reproduce the comparison

The run used Debian 13 x86-64, Linux 6.1.190+, Intel Xeon 2.60 GHz, Zig 0.17.1,
Python 3.13.5, GNU coreutils 9.7 and static BusyBox 1.36.1. The BusyBox SHA-256 was
`d7cce939adb09a41a22a5f846d22ba8d576b38dbb2b46a5c77a3a3e27ec52520`.

Install the named commands, including `bsdextrautils`, `fd-find`, `gawk`, `gettext-base`,
`jq`, `mawk`, `moreutils`, `ripgrep`, `tree`, `unzip`, `uuid-runtime`, `xxd` and `zip`.
The runner requires `/usr/bin/busybox` with the applets in [programs.py](programs.py).

```bash
# Build the stripped driver and a small Linux measurement parent from the repository root.
set -eu
out=$(mktemp -d)
zig cc -target x86_64-linux-musl -Os -s -static -Wall -Werror bench/utils/measure.c -o "$out/measure"
for side in command standard; do
  zig build-exe -O ReleaseSafe -fstrip -fsingle-threaded -fno-unwind-tables \
    --dep kernel --dep utils --dep utility_jobs -Mroot=bench/utils/$side.zig \
    -O ReleaseSafe --dep kernel --dep utils -Mutility_jobs=src/utils/jobs.zig \
    -O ReleaseSafe -Mkernel=src/kernel/root.zig -O ReleaseSafe -Mutils=src/utils/root.zig \
    -femit-bin="$out/$side"
done

# Pin one idle CPU. Replace the samples only after every comparison passes.
taskset -c 2 python3 -B bench/utils/programs.py \
  "$out/command" "$out/measure" "$out/standard" > "$out/raw.csv"
python3 -B bench/utils/report.py < "$out/raw.csv" > "$out/results.md"
cp "$out/raw.csv" bench/utils/programs.csv
cp "$out/results.md" bench/utils/results.md
```

### Read the measurements

Each workload runs once per subject before 12 serial rounds. Each round rotates the first
subject by one slot. `measure.c` times fork through `wait4` on a monotonic clock, with regular
files for stdin and stdout. Fixture setup and validation fall outside that interval.

`wait4` reports user plus system CPU at microsecond resolution and peak RSS in KiB.
CPU includes children the command reaps. RSS counts the largest process, not the process tree.
Bytes count the complete driver, multicall binary or command file once per row.

The child inherits a memory floor from the launcher before exec. An exit-only program reported
776 KiB under dynamic glibc and 36 KiB under static musl. Use the same static launcher for both
sides of a comparison. The CSV also records minor page faults.

The separate `standard` control uses `std.process.Init` with the same registry, job slot and loop.
The minimal entry uses synchronous I/O, page allocation and no alternate signal stack.
`strace -c` counted 4 system calls for `true` versus 17 for the control outside the timed runs.

Both drivers reserve one zero-filled `Job.Storage` slot. The kernel skips the first root state
clear only in a new slot. Reuse clears the program state. Peak RSS counts resident pages,
not the full address range of the slot.

File sizes exclude shared libraries, script interpreters and helper commands.
`gunzip`, `zcat`, `which` and `shasum` use scripts here. Never sum rows to estimate an install.
The CSV records the resolved executable and the report labels the zembed workload.

`xargs` runs embedded children in zembed and external commands on Linux.
BusyBox `timeout` leaves a watchdog outside the measured process tree, so both timeout names
use GNU `timeout` alone. The BusyBox subset also omits incompatible options such as `split -n`.

### Match each workload

[Jobs](programs.py) use 512 shuffled text records, 8 KiB of binary data or the case-specific
inputs in `cases()`. [Library cases](extra.py) include filesystem effects and random outputs.
The runner rejects missing names, missing commands, wrong statuses, stderr and changed outputs.

Every invocation must match the host preflight bytes and expected file effects.
`cmp`, `diff` and `false` exit 1. `yes` must emit exactly 16 KiB of repeated lines.
The job exhausts fuel (driver exit 125) and external producers hit `SIGXFSZ`. Other commands exit 0.

`egrep` and `fgrep` use `grep -E` and `grep -F` on the host. `gtimeout` uses `timeout`.
`md5` compares the digest without `md5sum`'s stdin label. `fd` uses single-threaded `fdfind`
without ignore files. `tree` uses ASCII branches.

The runner decodes gzip and zip output and checks the zip member name.
It validates UUID version and variant, shuffled line membership and temporary directory names,
modes and contents before comparison. These checks allow different encodings and random choices.

## Historical job control

Run from the repository root on Linux with Zig 0.17.1. Use an idle CPU for both binaries.
The baseline lacks `wc -l FILE`, so only the candidate measures it.

```bash
# Build the same driver against both source trees in a fresh sibling directory.
set -eo pipefail
out=$(mktemp -d ../utils.XXXXXX)
git archive e989094 src | tar -x -C "$out"
build() {
  zig build-exe -O ReleaseSafe -fstrip --dep kernel --dep utility_jobs -Mroot=bench/utils/main.zig \
    -O ReleaseSafe --dep kernel --dep utils -Mutility_jobs="$1/utils/jobs.zig" \
    -O ReleaseSafe -Mkernel="$1/kernel/root.zig" -O ReleaseSafe -Mutils="$1/utils/root.zig" \
    -femit-bin="$out/$2"
}
build "$out/src" before
build src after
wc -c "$out/before" "$out/after"

# Alternate which binary runs first in each pair. Keep the raw samples.
before() { taskset -c 2 "$out/before" 2>>"$out/before.txt"; }
after() { taskset -c 2 "$out/after" --wc 2>>"$out/after.txt"; }
for i in {1..5}; do before; after; after; before; done
for side in before after; do
  echo "$side median ns/job"
  sort -k1,1 -k2,2n "$out/$side.txt" | awk '++n[$1]==5 {a[$1]=$2} n[$1]==6 {print $1,(a[$1]+$2)/2}'
done
```

Each process checks exact stdout before timing 1,000 fresh jobs per case on the same 16 KiB input.
Each job reuses warm storage. Wall time includes admission, input transfer, execution, status and
stream checks, and teardown. The host answers one kernel read from memory, without filesystem I/O.
Sizes count the whole stripped benchmark executable, not a production binary.

## Direct calls isolate utility work

`direct.zig` and `psh.rs` reuse the same shuffled 1,024 records and caller buffers.
The former calls `utils.run`. One untimed shell dispatch lends the Rust driver a `UtilCtx`.
Each timed Rust call resets its streams, invokes the pinned registry function and flushes.

Both drivers check exact output before the batch, then check status and stderr on every call.
Neither driver starts a child command. Neither measures a kernel job, shell parsing or durable I/O.
The Rust driver excludes registry lookup. Zig includes name dispatch and argument validation.

```bash
# Use Zig 0.17.1, Rust 1.100.1, GNU time and Python 3.13 on Linux x86-64.
set -eo pipefail
out=$(mktemp -d ../direct.XXXXXX)
git archive e470039 src | tar -x -C "$out"
for side in before after; do
  source=src
  if [ "$side" = before ]; then source="$out/src"; fi
  zig build-exe -O ReleaseSafe -fstrip --dep utils -Mroot=bench/utils/direct.zig \
    -O ReleaseSafe -Mutils="$source/utils/root.zig" -femit-bin="$out/$side"
done

# Use the pinned Nanocode checkout without edits or extra dependencies.
test "$(git -C ../nano rev-parse HEAD)" = 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
CARGO_TARGET_DIR="$PWD/$out/target" cargo +1.100.1 build --offline --release --locked \
  -p psh --manifest-path ../nano/crates/patches/psh/Cargo.toml
flags=()
for path in "$out"/target/release/build/*/*/out; do flags+=(-L "$path"); done
rustc +1.100.1 "${flags[@]}" --edition=2024 -O -Cstrip=symbols \
  --extern psh_engine --extern psh_utils --extern nanocode_sys bench/utils/psh.rs -o "$out/psh"
taskset -c 2 python3 bench/utils/compare.py "$out/before" "$out/after" "$out/psh" > "$out/raw.csv"
```

Each row reports mean wall and thread CPU nanoseconds per call, peak process KiB and executable bytes.
Twenty batches alternate order. Each utility batch runs 500 calls. A control runs 100,000 iterations.
RSS includes startup and the untimed output check.

The control copies the expected output between hot buffers. For `wc -l` and `grep -c 0000`,
it counts LF bytes instead. These controls measure movement or scanning alone, without parsing,
selection or ordering. They do not measure sustained memory bandwidth.

## Four filters used less CPU

The table reports median thread CPU in ns per call on Linux x86-64, Intel Xeon 2.60 GHz.
The last two columns show nearest-rank p95 across batch means, rather than individual requests.

| Stdin | e470039 | Candidate | psh | Control | Candidate p95 | psh p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `sort` | 178290 | 23620.5 | 66681 | 88 | 25641 | 69340 |
| `head` | 677.5 | 235.5 | 1503 | 2 | 304 | 1629 |
| `tail` | 11067.5 | 184 | 610.5 | 2 | 233 | 668 |
| `wc -l` | 33782 | 575 | 7154 | 419 | 649 | 7488 |
| `grep -c 0000` | 13805 | 13884 | 48274.5 | 418 | 14522 | 51191 |
| `uniq` | 11928 | 11976.5 | 27199 | 87.5 | 12636 | 28225 |
| `cat` | 116 | 117 | 2180 | 88 | 128 | 2316 |

All seven calls lost to the controls. The three unchanged commands cost 0.4–0.9% more CPU than
the baseline. Median peak RSS rose 36–40 KiB except for sort, which fell 28 KiB.
The stripped Zig driver grew from 765,416 to 766,824 bytes. The Rust driver occupied 12,649,744 bytes.

The sort input favors radix passes: every record has the same width and only four columns vary.
Short lists, variable widths, custom ordering and missing final separators still use comparison sort.
The results do not predict those workloads or the cost of a shell, job or Wasm host.
