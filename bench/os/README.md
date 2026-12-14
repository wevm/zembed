# A saved answer and a fresh read

The [Zig SDK worker](native.zig) runs [the checked workload](../../tests/sdk/examples/programs.zig) itself. Each adapter checks `11\n31\n` after `jq` and numeric sort, then `42` after Python appends the sum. A peer appends `B` before JavaScript resumes. Only `42/42B` passes.

The cell stops at `calculate`. The host keeps the private volume and receipt in memory and restores the cell from bytes. This checks a lost cell, not process loss, persistent recovery or transfer between SDKs.

## Smaller checkpoints leave 42 losses in 291 comparisons

At [818eaa3](https://github.com/wevm/zembed/commit/818eaa3a8cd15949f71c9718fd98908f7bab1ed1),
all 24,400 turns returned `42/42B`. The [20 rounds](818eaa3.csv) used Node 26.13.1 on four
Linux x86-64 virtual CPUs. The [same gate](compare.jq) rejected 42 of 291 comparisons.
The [metrics](818eaa3.txt) include every rank and size.

| SDK | Losses to Nanocode | Losses to Linux host | Cold snapshot, one owner p50 |
| --- | ---: | ---: | ---: |
| Zig | 0 | 0 | 765 B |
| Rust | 1 | 0 | 798 B |
| Wasm on Node | 30 | 11 | 779 B |

The dictionary uses an unrelated tool wait. All three SDKs beat Nanocode's 988-byte delta.
Rust lost one warm resume p95 at one owner, 471 µs against 439 µs.
Wasm lost all twelve burst ranks. At 50 owners its median burst took 1,564 ms against
419 ms for Nanocode and 889 ms for the host.

| 50 warm owners, p50 | Wall ms | CPU ms | Resume ms | Snapshot bytes |
| --- | ---: | ---: | ---: | ---: |
| Zig | 70.49 | 70.16 | 8.42 | 38,249 |
| Rust | 30.34 | 30.12 | 7.54 | 39,899 |
| Wasm on Node | 91.65 | 171.04 | 13.61 | 38,946 |
| Nanocode | 198.10 | 192.44 | 16.54 | 49,400 |

At one owner, the Wasm cold peak reached 75.22 MB against 37.80 MB for Nanocode.
In a [separate 40-round control](floor-7c616a0.csv), even the lowest empty Node peak
exceeded the highest Nanocode peak, 43,256 versus 38,236 KiB. The gate subtracts nothing.

## Earlier runs favored Nanocode on restore

[Raw samples](samples.csv) and [Uphill lines](metrics.txt) cover 20 rounds per stack and fleet size at [131477f](https://github.com/wevm/zembed/commit/131477f30ba2530ccbb8dbe411ccbdd69d8747f4). All 24,400 turns passed on Linux 6.1.190+, four Intel Xeon virtual CPUs at 2.60 GHz and 7.8 GiB RAM. The run took 246.60 seconds.

Times below cover the whole fleet in milliseconds. Wall columns show p50 / p95. CPU, peak RSS in decimal MB, resume and concurrent burst show p50. The last column includes two turns per process.

| Stack | Owners | Cold wall | Warm wall | Warm CPU | Peak MB | Warm resume | Burst |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| native | 1 | 4.62 / 5.81 | 3.73 / 4.93 | 3.71 | 7.63 | 1.50 | 9.13 |
| rust | 1 | 3.32 / 4.61 | 2.31 / 2.94 | 2.31 | 7.12 | 1.41 | 6.85 |
| wasm | 1 | 58.17 / 68.23 | 7.14 / 9.86 | 18.98 | 79.26 | 3.47 | 137.37 |
| nano | 1 | 31.12 / 36.88 | 5.70 / 7.16 | 5.28 | 38.74 | 0.54 | 45.71 |
| host | 1 | 23.00 / 28.22 | 21.65 / 26.14 | 23.24 | 52.33 | 0.04 | 91.54 |
| native | 10 | 35.29 / 42.88 | 31.26 / 41.40 | 31.18 | 9.56 | 13.74 | 26.22 |
| rust | 10 | 25.32 / 33.68 | 21.34 / 29.00 | 21.31 | 9.10 | 13.69 | 20.59 |
| wasm | 10 | 166.93 / 200.94 | 61.06 / 68.69 | 99.82 | 104.05 | 32.52 | 482.24 |
| nano | 10 | 272.21 / 304.31 | 54.26 / 71.31 | 52.31 | 81.10 | 5.38 | 115.27 |
| host | 10 | 223.61 / 274.07 | 215.48 / 238.08 | 227.31 | 56.44 | 0.55 | 229.88 |
| native | 50 | 164.50 / 190.83 | 157.48 / 174.16 | 157.08 | 18.12 | 69.45 | 135.34 |
| rust | 50 | 118.02 / 142.54 | 104.88 / 129.38 | 104.49 | 17.86 | 66.00 | 110.81 |
| wasm | 50 | 629.27 / 702.09 | 294.93 / 325.63 | 439.19 | 195.84 | 149.86 | 2318.88 |
| nano | 50 | 1222.69 / 1392.23 | 279.79 / 309.03 | 265.42 | 257.31 | 27.41 | 522.33 |
| host | 50 | 1083.92 / 1181.33 | 1023.34 / 1095.58 | 1098.11 | 67.68 | 2.52 | 1106.33 |

Nanocode restored a 988-byte delta against a shared image. Zig serialized 14,838 bytes per session. Copying that many hot bytes took 106 ns at p50. Restoring the cell and finishing the read took 1.50 ms. Raw copy speed alone cannot explain that gap.

The stripped workers measured 3,437,416 bytes for Zig, 4,150,552 for Rust and 100,768,184 for Nanocode. Nanocode built a 20,161,270-byte Python data blob. The optimized Wasm modules totalled 1,518,850 bytes: 863,836 for JavaScript, 253,413 for shell with files, 223,417 for jobs and 178,184 for Python.

## The driver distorted bursts, validation dominates native restore

The old driver spent 69.55% of user CPU samples under `os_bench.run` in a native-only round. `SmpAllocator.alloc` and `SafeAllocator.alloc` alone took 34.56% and 17.65%. Each concurrent worker now uses 64 KiB of private scratch for pipes. The spawn pool uses the page allocator.

With the same worker, the driver's `run` share fell to 0.63%. The two profiles collected 1,632 and 475 samples. The 50-process group took 405 and 141 ms respectively. These single runs diagnose the driver. Use the 20-round table for comparisons.

Across 100 native turns, `perf` attributed 65.49% of 849 user CPU samples to `CellContext.thaw`. [Program.check](../../src/restore.zig#L46) took 44.52% of all samples and `gc.verifyHeap` took 13.19%. Inclusive shares overlap. These samples exclude kernel time.

Both stacks restore from bytes, deliver the saved receipt, then read the live log. [Nanocode](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/patches/djs/crates/djs-embed/src/park.rs#L289) checks a fingerprint and restores a heap delta against a shared script image. Zig validates bytecode and register windows on restore. The host keeps its promise live, so exclude it from restore rankings.

```sh
# Profile separately from the timed run. Keep symbols only in the profile build.
zig build bench-os -Doptimize=ReleaseSafe -Dstrip=false -p zig-out/profile
perf record -o zig-out/thaw.data -e cpu-clock:u -F 4000 --call-graph dwarf,16384 \
  zig-out/profile/bin/bench-os 50
perf report -i zig-out/thaw.data --stdio --no-call-graph --percent-limit 2

# Compare drivers on one native worker. The old driver uses the same native path.
git show 1e53f6b:tools/os_bench.zig > zig-out/old.zig
zig build-exe zig-out/old.zig -O ReleaseSafe -femit-bin=zig-out/bin/old
for driver in old os-driver; do
  perf record -o zig-out/$driver.data -F 1000 -e cpu-clock:u -g \
    zig-out/bin/$driver 1 zig-out/$driver.csv native
  perf report -i zig-out/$driver.data --stdio --no-call-graph --percent-limit 0.1
done
```

## Run from the repository root

Use Linux x86-64, Zig 0.17.1, Binaryen 133, Rust 1.100.1, Node 26.13.1 and TypeScript 7.0.2. The native stack alone needs only Zig. The Wasm worker enables V8 custom descriptors.

```sh
# Build the native worker and the standalone driver.
zig build bench-os -Doptimize=ReleaseSafe
zig build-exe tools/os_bench.zig -O ReleaseSafe -femit-bin=zig-out/bin/os-driver

# Build the two other SDK workers.
zig build wasm
npx --yes --package typescript@7.0.2 tsc --ignoreConfig --noCheck \
  --module nodenext --target esnext --rootDir bindings/ts/src \
  --outDir bindings/ts/dist bindings/ts/src/lite/index.ts bindings/ts/src/programs/index.ts
cp zig-out/bin/zembed-jobs.wasm bindings/ts/dist/internal/
cargo build --manifest-path bench/os/rust/Cargo.toml --release --locked
cp bench/os/rust/target/release/os-rust zig-out/bin/bench-os-rust

# Build Nanocode separately with its own Cargo profiles, patches and lockfile.
git clone https://github.com/nanocodexyz/nanocode ../nano
git -C ../nano checkout 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
(cd ../nano && sh "$OLDPWD/bench/os/nano/build.sh")
cp ../nano/target/zembed-os/programs zig-out/bin/bench-os-nano

# Supply a new CSV path. Omit any stacks outside the comparison.
zig-out/bin/os-driver 20 zig-out/os.csv native rust wasm nano host > zig-out/os.txt

# Compare a complete five-stack run. A tie or loss exits 1 after all rows print.
jq -Rne --rawfile metrics zig-out/os.txt -f bench/os/compare.jq zig-out/os.csv
```

The driver appends to `UPHILL_METRICS` if set. Otherwise it prints lines such as `native: os-1-cold-wall-p50 4617281ns`. A one-round smoke run checks all fleet sizes. Use at least 20 rounds for percentiles.

The [comparison](compare.jq) requires 20–100 rounds and takes worker sizes from the same run's metrics.
Each SDK faces 67 Nanocode comparisons and 30 host comparisons. The host lacks comparable restore, snapshot, peak memory and size numbers.
Burst counts once per width and rank. Copy cost stays a hardware control.

## Native restore wins every rank but snapshots still cost four times as much

At `ea2ca89`, [20 rounds](ea2ca89.csv) returned `42/42B` on all 24,400 turns.
The [gate](ea2ca89.txt) rejected 81 of 291 comparisons. Zig and Rust each lost only
the 12 snapshot ranks. Wasm lost 45 ranks to Nanocode and 12 to the host.

| 50 warm owners, p50 | Wall | CPU | Resume | Snapshot bytes | Burst, both turns |
| --- | ---: | ---: | ---: | ---: | ---: |
| Zig | 72.34 ms | 72.01 ms | 8.42 ms | 204,000 | 77.61 ms |
| Rust | 32.82 ms | 32.44 ms | 7.51 ms | 198,150 | 61.83 ms |
| Wasm | 95.18 ms | 198.20 ms | 13.44 ms | 200,900 | 1,639.05 ms |
| Nanocode | 197.67 ms | 191.93 ms | 16.40 ms | 49,400 | 409.36 ms |

The v13 reader restores the prelude from the embedded realm. Omitting the duplicate saves
10,758 bytes per owner. Nanocode counts a delta against a shared script image.
Wasm won warm resume at 50 owners by median but lost nine of twelve resume ranks overall.

## Earlier rotations lost every native restore comparison

At `e704241`, all 24,400 turns in [20 rounds](e704241.csv) returned `42/42B`.
The gate still rejects 111 of 291 [comparisons](e704241.txt). Zig and Rust each miss all
24 restore and snapshot ranks against Nanocode. Wasm misses 50 against Nanocode and 13 against the host.

| 50 warm owners, p50 | Wall | CPU | Resume | Snapshot bytes | Burst, both turns |
| --- | ---: | ---: | ---: | ---: | ---: |
| Zig | 108.49 ms | 108.16 ms | 39.54 ms | 741,900 | 95.81 ms |
| Rust | 69.72 ms | 69.35 ms | 40.20 ms | 736,050 | 79.36 ms |
| Wasm | 197.70 ms | 315.38 ms | 89.47 ms | 738,800 | 1,885.36 ms |
| Nanocode | 202.00 ms | 195.36 ms | 17.46 ms | 49,400 | 424.19 ms |

Wasm led Nanocode by 4.30 ms on warm wall time but spent 120.02 ms more CPU.
It lost every burst comparison to both competitors. The two runs used separate rotations, so rank changes alone cannot establish a speedup.

The [20 rounds](e470039.csv) at `e470039` miss 117 of 291 [comparisons](e470039.txt).
Zig and Rust each lose 24 to Nanocode, all on restore and snapshot bytes.
Wasm misses 54 against Nanocode and 15 against the host. Each comparison uses observed ranks without a significance claim.

For 50 warm owners, Zig, Rust and Wasm resume in 40.54, 40.96 and 89.62 ms at p50.
Nanocode resumes in 17.37 ms. Its snapshots occupy 49,400 bytes against 741,900, 736,050 and 738,800 bytes respectively.
Wasm takes 1,893 ms for the burst against Nanocode's 427 ms.

## What each stack runs

| Stack | JavaScript | Files, shell and Python | Limits of the comparison |
| --- | --- | --- | --- |
| `native` | Zig SDK | `Os.createLite` with `fs`, `sh`, `python` | Default grants and limits, then a narrower worker and reader |
| [rust](rust/src/main.rs) | Rust SDK | `Os::create_lite` with `fs`, `sh`, `python` | Same worker program list and reader paths as Zig |
| [wasm](wasm.mjs) | TypeScript SDK | `Os.create` with `fs`, `sh`, `python` | Shared compiled cell, shell and Python modules. SDK loads jobs during creation |
| [nano](nano/programs.rs) | djs `park` and `parked` | Nanocode workspace worker, `WorkspaceFs` over `MemStore`, patched psh and embedded RustPython | Builds a shared script image on cold start. Uses `printf` for the peer append. No nested SDK read grant |
| [host](host.mjs) | V8 context | Private directory, dash, jq, GNU sort and cat, isolated CPython | Fixed trusted scripts only. A live promise replaces snapshot and restore. No guest isolation claim |

Before timing, the driver runs each SDK's `check` mode. It requires the allowed answer, denial of a host path and read-only writes, and intact `42B`. Native Zig and Wasm also check unavailable JS host globals and a removed utility. Only `host` launches host utilities.

The host used dash 0.5.12, jq 1.7, GNU coreutils 9.7 and CPython 3.13.5. With Node, the six executables totalled 157,511,336 bytes. That excludes shared libraries and Python's standard library. The driver omits a host size score.

## Read the samples

The [driver](../../tools/os_bench.zig) rotates stack order each round. It runs one stack at a time on the same four virtual CPUs. It stops on an error, unexpected stderr, a missing pass or a wrong answer. A partial CSV never produces metrics.

- **Fleet.** Each process creates 1, 10 or 50 independent owners, then runs one turn per owner serially. Cold includes creation and seeding. Warm reuses the owners, clears each log and repeats. Both exclude process startup, module compilation before entry and final teardown.
- **Resume.** Time from restore through the final answer includes delivery and the fresh file read. Each row sums resume time and snapshot bytes across owners. Host snapshot zero means unavailable.
- **CPU.** User plus system CPU spans each pass. Host adds waited child counters from `/proc/self/stat` at 100 Hz. Their 10 ms granularity limits single-session comparisons.
- **Peak.** Linux reports the process high-water RSS through each pass. Warm includes the cold peak. Node includes its runtime but excludes child RSS.
- **Burst.** A separate concurrent run launches one process per session. It times the group from launch through both turns and exit, including Wasm compilation. The two rows repeat one burst sample. No barrier aligns warm turns.
- **Copy.** The driver copies the cold fleet's snapshot byte count between hot contiguous buffers. It reports mean nanoseconds over 16 MiB of copies, bounded to 8–4,096 repetitions. Both rows repeat that control. It measures byte movement alone, not a bound on interpreter work.
- **Ranks.** For each metric, sort the rounds and take the nearest rank, rounded up. With 20 rounds, p50 and p95 select samples 10 and 19. A percentile describes a fleet pass, not one session in that pass.
- **Size.** `os-size` counts stripped native worker bytes or all four optimized Wasm modules before compression. It excludes Node, SDK JavaScript and shared libraries. These numbers describe artifacts, not installed footprints.

The [systems plan](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/docs/RELEASE-CHAIN.md#L71-L82) also covers live conversations and release comparisons. This workload has no model or network, durable store, 4 KiB edit, optional Python package imports, Nanocode Wasm row or release verdict.
