# A saved answer and a fresh read

The [Zig SDK worker](native.zig) runs [the example](../../examples/programs.zig) itself. Each adapter checks `11\n31\n` after `jq` and numeric sort, then `42` after Python appends the sum. A peer appends `B` before JavaScript resumes. Only `42/42B` passes.

The cell stops at `calculate`. The host keeps the private volume and receipt in memory and restores the cell from bytes. This checks a lost cell, not process loss, persistent recovery or transfer between SDKs.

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

The driver appends to `UPHILL_METRICS` if set. Otherwise it prints lines such as `native: os-1-warm-wall-p50 3000000ns` (illustrative). A one-round smoke run checks all fleet sizes. Use at least 20 rounds for percentiles.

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
