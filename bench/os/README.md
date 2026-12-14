# A saved answer and a fresh read

The [Zig SDK worker](native.zig) runs [the example](../../examples/programs.zig) itself. Each adapter checks `11\n31\n` after `jq` and numeric sort, then `42` after Python appends the sum. A peer appends `B` before JavaScript resumes. Only `42/42B` passes.

The cell stops at `calculate`. The host keeps the private volume and receipt in memory and restores the cell from bytes. This checks a lost cell, not process loss, persistent recovery or transfer between SDKs.

## Rust led the serial passes, Nanocode led the 50-process burst

[Raw samples](samples.csv) and [Uphill lines](metrics.txt) cover 20 rounds per stack and fleet size at [1d2aabe](https://github.com/wevm/zembed/commit/1d2aabe157975c57d6be819f8fb7c6a9be20b363). All 24,400 turns passed on Linux 6.1.190+, four Intel Xeon virtual CPUs at 2.60 GHz and 7.8 GiB RAM. The run took 356 seconds.

Times below cover the whole fleet in milliseconds. Wall columns show p50 / p95. CPU, peak RSS in decimal MB, resume and concurrent burst show p50. The last column includes two turns per process.

| Stack | Owners | Cold wall | Warm wall | Warm CPU | Peak MB | Warm resume | Burst |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| native | 1 | 5.96 / 6.83 | 5.01 / 5.82 | 5.01 | 11.60 | 1.17 | 11.67 |
| rust | 1 | 4.30 / 5.16 | 3.32 / 4.36 | 3.32 | 11.02 | 1.10 | 9.08 |
| wasm | 1 | 44.52 / 50.76 | 5.62 / 6.34 | 17.38 | 77.66 | 2.79 | 148.79 |
| nano | 1 | 29.43 / 33.59 | 5.57 / 7.26 | 5.25 | 38.68 | 0.49 | 40.29 |
| host | 1 | 21.65 / 25.25 | 19.92 / 25.64 | 22.92 | 52.32 | 0.04 | 80.50 |
| native | 10 | 43.89 / 55.10 | 40.67 / 46.60 | 40.64 | 13.51 | 10.85 | 38.62 |
| rust | 10 | 34.29 / 42.62 | 31.27 / 38.74 | 31.24 | 12.85 | 10.67 | 42.54 |
| wasm | 10 | 124.68 / 155.38 | 44.58 / 58.27 | 69.55 | 107.87 | 23.09 | 537.04 |
| nano | 10 | 245.24 / 287.00 | 49.90 / 58.82 | 47.82 | 81.22 | 4.80 | 117.11 |
| host | 10 | 212.28 / 232.09 | 188.88 / 217.65 | 204.30 | 56.48 | 0.46 | 224.77 |
| native | 50 | 226.40 / 234.36 | 213.48 / 226.93 | 213.09 | 21.98 | 56.24 | 1946.35 |
| rust | 50 | 164.02 / 189.04 | 158.61 / 190.71 | 158.41 | 21.05 | 53.88 | 1862.89 |
| wasm | 50 | 424.25 / 521.83 | 224.46 / 269.72 | 247.52 | 240.53 | 114.45 | 3156.40 |
| nano | 50 | 1194.99 / 1334.70 | 258.42 / 358.70 | 247.92 | 257.27 | 23.91 | 1387.57 |
| host | 50 | 1021.11 / 1286.30 | 966.33 / 1114.73 | 1033.03 | 67.61 | 2.30 | 1726.63 |

Nanocode restored a 988-byte delta against a shared image. Zig serialized 14,822 bytes per session. Copying that many hot bytes took 90 ns at p50. Restoring the cell and finishing the read took 1.17 ms. Raw copy speed alone cannot explain that gap.

The stripped workers measured 2,999,144 bytes for Zig, 3,820,648 for Rust and 100,768,184 for Nanocode. Nanocode built a 20,161,270-byte Python data blob. The optimized Wasm modules totalled 1,196,126 bytes: 778,911 for JavaScript, 245,231 for files and shell, and 171,984 for Python.

The filesystem module exceeds the 18,000-byte ceiling. A clean build of `562c4e0` produced identical bytes. `zig build verify` failed only this budget. No ceiling changed.

## Run from the repository root

Use Linux x86-64, Zig 0.17.1, Binaryen 133, Rust 1.100.1, Node 26.13.1 and TypeScript 7.0.2. The native stack alone needs only Zig. The Wasm worker needs V8 custom descriptors for Binaryen's optimized volume.

```sh
# Build the native worker and the standalone driver.
zig build bench-os -Doptimize=ReleaseSafe
zig build-exe tools/os_bench.zig -O ReleaseSafe -femit-bin=zig-out/bin/os-driver

# Build the two other SDK workers.
zig build wasm
npx --yes --package typescript@7.0.2 tsc --ignoreConfig --noCheck \
  --module nodenext --target esnext --rootDir bindings/ts/src \
  --outDir bindings/ts/dist bindings/ts/src/lite/index.ts bindings/ts/src/programs/index.ts
cargo build --manifest-path bench/os/rust/Cargo.toml --release --locked
cp bench/os/rust/target/release/os-rust zig-out/bin/bench-os-rust

# Build Nanocode separately with its own Cargo profiles, patches and lockfile.
git clone https://github.com/nanocodexyz/nanocode ../nano
git -C ../nano checkout 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
(cd ../nano && sh "$OLDPWD/bench/os/nano/build.sh")
cp ../nano/target/zembed-os/programs zig-out/bin/bench-os-nano

# Supply a new CSV path. Omit any stacks outside the comparison.
zig-out/bin/os-driver 20 zig-out/os.csv native rust wasm nano host > zig-out/os.txt
```

The driver appends to `UPHILL_METRICS` if set. Otherwise it prints lines such as `native: os-1-cold-wall-p50 5962021ns`. A one-round smoke run checks all fleet sizes. Use at least 20 rounds for percentiles.

## What each stack runs

| Stack | JavaScript | Files, shell and Python | Limits of the comparison |
| --- | --- | --- | --- |
| `native` | Zig SDK | `Os.createLite` with `fs`, `sh`, `python` | Default grants and limits, then a narrower worker and reader |
| [rust](rust/src/main.rs) | Rust SDK | SDK files and shell, native Python ABI | One serial Python machine per process |
| [wasm](wasm.mjs) | TypeScript SDK | SDK files and shell, Python Wasm ABI | One Python instance per owner, shared compiled modules |
| [nano](nano/programs.rs) | djs `park` and `parked` | Nanocode workspace worker, `WorkspaceFs` over `MemStore`, patched psh and embedded RustPython | Builds a shared script image on cold start. Uses `printf` for the peer append. No nested SDK read grant |
| [host](host.mjs) | V8 context | Private directory, dash, jq, GNU sort and cat, isolated CPython | Fixed trusted scripts only. A live promise replaces snapshot and restore. No guest isolation claim |

At [562c4e0](https://github.com/wevm/zembed/commit/562c4e05cd7c908aa8a5cb2c754d5f6ff1049789), Rust and TypeScript lack `py` registration. Their adapters drive [the interpreter bridge](../../src/python/bridge.zig) directly. Only scoped SDK files answer reads and appends. These rows cannot establish Python registration or fuel parity.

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
- **Size.** `os-size` counts stripped native worker bytes or all three optimized Wasm modules before compression. It excludes Node, SDK JavaScript and shared libraries. These numbers describe artifacts, not installed footprints.

The [systems plan](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/docs/RELEASE-CHAIN.md#L71-L82) also covers live conversations and release comparisons. This workload has no model or network, durable store, 4 KiB edit, optional Python package imports, Nanocode Wasm row or release verdict.
