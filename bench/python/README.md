# Python CLI measurements

The [per-program tables at `7c616a0`](programs.md) compare CPython and Nanocode with the
[CLI](cli-7c616a0.csv) and [private SDK host](files-7c616a0.csv). The tables separate
process costs from additional iterations. [Reproduce the run](reproduce.md) or check
the [executable hashes](binaries.csv).

All 504 samples matched. Zembed led both controls on median CPU, wall and RSS across
20 CLI rows. One `print(42)` cost 0.223 ms CPU against 11.791 for CPython and 27.007
for Nanocode. CPython's negative `pin` estimate prevents a per-iteration ranking there.

`run.zig` invokes each executable with `-c SOURCE` on Linux. The same source, stdin bytes and
expected stdout apply to every engine. Each trial checks the exit code and every stdout byte.
Errors stay in the CSV and suppress that engine's metrics for the case. Stderr passes through.

## Historical runs

On 2026-12-14 the orb reported Linux 6.1.190+ on an x86_64 Intel Xeon at 2.60 GHz.
`lscpu` reported four logical CPUs on two cores. `taskset` selected CPU 2. The workload cgroup
had no CPU quota and a 6 GiB memory limit. The soft stack limit was 8 MiB.

The runner used `/usr/bin/python3` (3.13.5), Nanocode (RustPython 0.6.0, rustc 1.100.1,
GCC 14.2.0) and Zig 0.17.1 ReleaseSafe. Zembed's CLI allows 10 million fuel units,
2 MiB of heap and 256 KiB of stdin. The other CLIs do not apply equivalent VM limits.

Each run used identical CPython, RustPython and runner binaries. The digests identify successive
Zembed builds. The CSV files hold 1,400 successful process samples. The text files hold Uphill inputs.

| Build | Raw samples | Medians | SHA-256 |
| --- | --- | --- | --- |
| CPython | All | All | `889c603f0d17cb54060951bcf4c4f9b8c9ebd9e52b392c70209bbb9755d797d9` |
| RustPython | All | All | `a08d9bc4e40c8ff815b264788ec84100eca4931c53f1aceb58f6fa8f1d22f321` |
| Zembed before | [before.csv](before.csv) | [before.txt](before.txt) | `1b72ac2ad44f96b901825d6b05c795006afd9f868fea5e9c9d30734ed7c4aa60` |
| Zembed intermediate | [intermediate.csv](intermediate.csv) | [intermediate.txt](intermediate.txt) | `b55daf6b7023e6ee698c07dd36d3b57474d25cf62b27c90325f945110069b189` |
| Zembed optimized | [samples.csv](samples.csv) | [measurements.txt](measurements.txt) | `253e6265e6d6e413cac43806a4762cda22531430b7f925d7db617fba36c7d3bf` |
| Files without Zembed | [files.csv](files.csv) | [measurements.txt](measurements.txt) | Same controls |
| Zembed with stdin fusion | [final.csv](final.csv) | [final.txt](final.txt) | `9ee15c5c3a152c97be59db9f60f56775a79db8d2b4915f265eed7e2841b87d88` |
| Zembed CLI | [latest.csv](latest.csv) | [latest.txt](latest.txt) | `b2f7e8726560e255b337cb3165b1e6ba00b846e9220395cf08c757af1934a5b9` |
| Zembed SDK files | [private.csv](private.csv) | [latest.txt](latest.txt) | `8fbe991684ad0a6fa7dee0849f12d4b8b7118d2734491568696188746bfbdfdc` |

The last run measured 634,344 bytes for the CLI and 629,352 bytes for the SDK host.
The separate Wasm image occupied 175,136 bytes. These timings cover native code only.

| Median | Zembed | CPython | RustPython |
| --- | ---: | ---: | ---: |
| Start CPU, ms | 0.184 | 9.050 | 19.993 |
| Start RSS, bytes | 696320 | 8957952 | 24256512 |
| Warm stdin CPU, µs | 18.625 | 60.406 | 316.438 |
| Warm join CPU, µs | 1.062 | 0.680 | 7.479 |

Checked loop fusion and sliced range sums cut warm stdin from 124.438 µs and sum from
4,058.188 µs to 18.625 µs and 88.688 µs. CPython still wins the warm dictionary join.
The latest CPython pin difference lacked a positive median. The file cases compare private
memory with OS files, so they measure different storage costs and provide no durability comparison.

Two of seven optimized loop pairs had negative CPU differences. The warm loop estimate is noisy.
The first RustPython `pin` run had a negative median difference. `before.txt` omits that estimate.

## Line input

The [stream samples](streams.csv) compare fresh processes on CPU 2 under the same limits and pins.
Each engine reads identical bytes and prints one total. `lines` sums 512 integers per block.
`jsonl` parses 64 JSON records per block and skips 32 blank lines.

| Median CPU and peak RSS | Zembed | CPython | Embedded RustPython |
| --- | ---: | ---: | ---: |
| Lines, one block | 0.269 ms | 10.203 ms | 22.145 ms |
| Lines, one block RSS | 765,952 B | 8,884,224 B | 24,248,320 B |
| Lines, extra block | 11.281 µs | 59.375 µs | 670.000 µs |
| JSONL, one block | 0.355 ms | 18.390 ms | 50.981 ms |
| JSONL, one block RSS | 786,432 B | 10,592,256 B | 28,647,424 B |
| JSONL, extra block | 41.750 µs | 58.750 µs | 733.750 µs |

The [unfused run](unfused.csv) took 81.813 µs per extra numeric block.
Batching complete additions cut that estimate to 11.281 µs. JSONL estimates vary with startup noise.
Zembed's executable took 640,488 bytes against CPython's 6,832,784 and RustPython's 73,463,960.
The separate Python Wasm image took 180,982 bytes.

The JSONL workload adapts [cell-stats.py](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/scripts/cell-stats.py#L69-L81).
It sums one numeric field instead of retaining all rows. The benchmark does not run the full script.
Set `RUSTPYTHON` to the absolute path of the pinned executable for `node tests/python/run.ts`.

## Integer dictionary keys

The [index samples](indices.csv) compare the same three engines on CPU 2 across 420 processes.
`index` builds 512 decimal keys from a range and reads the last one. Each pair compares one build with 65 to reduce startup noise.

| Median | Zembed | CPython | Embedded RustPython |
| --- | ---: | ---: | ---: |
| CPU per extra index | 24.656 µs | 38.578 µs | 182.328 µs |
| Cold CPU | 220 µs | 10,170 µs | 21,695 µs |
| Cold peak RSS | 753,664 B | 9,027,584 B | 24,256,512 B |
| Batch peak RSS | 2,424,832 B | 8,982,528 B | 24,371,200 B |
| CPU per extra join | 0.975 µs | 0.727 µs | 6.423 µs |

The [shorter workload](../../tests/python/comprehensions.zig) fits both `b236dca` and the new interpreter.
Across 210 pairs per build, CPU per extra index fell from 134.875 to 23.250 µs. Median peak RSS for nine builds fell from 1,476 to 960 KiB.

Zembed's executable grew from 648,424 to 650,600 bytes. The separate Wasm image grew from 187,336 to 188,671 bytes.
`index-mixed` checks repeated IDs and a string that replaces an integer. The unrelated `join` workload still favors CPython.

## Reproduce

Use Zig 0.17.1 and Rust 1.100.1. Start at the Zembed root with a fresh sibling scratch directory.
The pinned Nanocode workspace supplies its own RustPython 0.6.0 patches and release profile.

```sh
# Build the engines and runner. Keep third-party sources and binaries outside this checkout.
set -eu
zig build python bench-python-files wasm-python -Doptimize=ReleaseSafe -Dstrip
zembed=$PWD/zig-out/bin/zembed-python
private=$PWD/zig-out/bin/python-files
scratch=$(mktemp -d "$PWD/../python.XXXXXXXX")
zig build-exe bench/python/run.zig -O ReleaseSmall -femit-bin="$scratch/pybench"
cd "$scratch"
pin=3bd6e6f9e1b4343e962145e738f57ea18c12ac04
git clone --depth 1 --no-checkout https://github.com/nanocodexyz/nanocode.git nano
git -C nano fetch --depth 1 origin "$pin"
git -C nano checkout --detach "$pin"
rustup toolchain install 1.100.1 --profile minimal
cargo +1.100.1 build --manifest-path nano/Cargo.toml --target-dir target \
    --release --locked -j3 -p nanocode-python-cli
rust=$PWD/target/release/nanocode-python
sha256sum /usr/bin/python3 "$rust" "$zembed"

# Pin the runner and its children to one logical CPU. Uphill reads the appended lines.
export UPHILL_METRICS=$PWD/measurements.txt
env -i PATH=/usr/bin:/bin UPHILL_METRICS="$UPHILL_METRICS" timeout 120 \
    taskset -c 2 ./pybench /usr/bin/python3 "$rust" "$zembed" >samples.csv

# The CLI denies files. Use the private SDK host for the two file cases.
env -i PATH=/usr/bin:/bin UPHILL_METRICS="$UPHILL_METRICS" timeout 120 \
    taskset -c 2 ./pybench /usr/bin/python3 "$rust" "$private" --files >private.csv
```

## Interpretation

Seven rounds rotate engine order and alternate single and batch order. Run engines serially.
The CSV records child user plus system CPU in microseconds, spawn-to-exit wall nanoseconds and
peak RSS bytes from Linux `wait4`. The runner excludes source generation and output checks.

- **Cold.** `cpu`, `wall` and `rss` report medians for a new process with one iteration.
  Cold describes the process, not the disk cache. `size` counts the executable alone, not
  shared libraries or external Python modules. Nanocode embeds optional packages.
- **Warm.** `warm` estimates CPU per extra iteration within one script. Each pair contributes
  `(batch CPU - single CPU) / (batch count - 1)`. Only positive medians produce a metric.
  Small differences near startup noise need caution. `batch-rss` measures the entire batch peak.
- **Streams.** `lines` and `jsonl` consume one pipe in one pass. The batch sends 33 numeric blocks or nine JSONL blocks.
- **Scope.** Other scripts use the same outer loop. A batch reads stdin once and repeats the
  reduction, including splitting and conversion. Each iteration prints its result. Warm excludes
  new command dispatch and does not measure interpreter pooling or fresh module namespaces.

## Sources

Nanocode's [shell](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/shell.rs#L163-L216)
buffers stdin, applies limits and passes files to the interpreter. It can reuse a local interpreter
or route to a native one. This comparison runs the
[standalone program](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/psh.rs#L228-L285)
instead. It starts `Python::new` and runs the embedded VM with process streams.

`pin` adapts [release-train.sh](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/scripts/release-train.sh#L81-L84).
It decodes stdin with `json.loads` and uses two lookups instead of dictionary unpacking.
The development dependency overrides the regular one. This release script runs outside the agent.

`summary` and `append` adapt the simulator's
[summary](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode-sim/src/workspacecrash.rs#L1171-L1187)
and [flushed writes](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode-sim/src/workspacecrash.rs#L1789-L1795).
They use fixed relative paths, reset contents and print a readback. `join` substitutes a dictionary
for the files. None of these scripts represents a production traffic distribution.
