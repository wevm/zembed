# Durable Git still favors the native host

Across 60 rounds, the Node SDK beat the durable Nanocode host in only five fresh Git batches
at each response policy. Node won 59 fixed and 53 varied POST batches, and most replay batches.
The candidate does not establish a consistent fresh Git p95 gain over `2b9464f`.

## Three clients commit each hop twice

The [runner](durable.mjs) rotates all six orders ten times on one Linux CPU.
Each batch sends 50 fresh IDs followed by 250 replays after quota exhaustion.
The [fixture](fixture.mjs) verifies 32 KiB binary echoes and Git discovery against a local repository.

Both Node versions call the scoped SDK with utility arguments. The [competitor](nano.rs) runs
the [pinned Nanocode shell](https://github.com/nanocodexyz/nanocode/tree/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell)
and passes its actual Fetch through the scoped Rust SDK. Nanocode alone supplies no such journal.

Each host grants only `local.test`, limits each exchange to five seconds and uses SQLite WAL
with `synchronous=FULL`. Both reserve before dispatch and commit the outcome before delivery.
The runner checks saved plans, caps, bodies, quota and exact dispatch counts after close.

The native shell parses commands and selects Git heads inside the timer. Node returns packets
and checks heads outside it. Rust uses blocking loopback TCP with socket timeouts, Node uses
HTTP with an abort signal. These timings do not compare cancellation latency.

## Isolated Node heaps reduce interference

One worker per Node version separates client heaps from each other and the fixture.
The [fixed run](isolated-fixed.jsonl) allows 65,536 response bytes.
The [varied run](isolated-vary.jsonl) subtracts the ID, forcing a planner miss on every call.

All times use milliseconds. Fresh and replay show batch median / p95, with p95 at rank 57 of 60.
Request shows the median of 60 within-batch p95s (rank 48 of 50), then pooled p95 (rank 2,850 of 3,000).

| Case | Client | Fresh | Request | Replay |
| --- | --- | ---: | ---: | ---: |
| Git fixed | 2b9464f | 106.39 / 134.96 | 2.88 / 3.19 | 10.84 / 20.45 |
| Git fixed | Candidate | 100.22 / 141.03 | 2.49 / 3.13 | 10.63 / 21.22 |
| Git fixed | Nano + Rust | 86.78 / 112.63 | 2.15 / 2.42 | 19.12 / 23.27 |
| Git varied | 2b9464f | 102.31 / 142.46 | 2.72 / 3.14 | 13.66 / 26.17 |
| Git varied | Candidate | 101.65 / 125.06 | 2.62 / 2.92 | 14.19 / 26.51 |
| Git varied | Nano + Rust | 85.02 / 103.09 | 2.17 / 2.36 | 18.11 / 25.48 |
| POST fixed | 2b9464f | 170.76 / 231.79 | 8.18 / 8.07 | 131.84 / 160.91 |
| POST fixed | Candidate | 167.16 / 213.21 | 7.23 / 7.62 | 125.85 / 140.82 |
| POST fixed | Nano + Rust | 231.18 / 280.34 | 8.09 / 8.16 | 464.50 / 511.79 |
| POST varied | 2b9464f | 190.29 / 228.65 | 8.12 / 8.30 | 202.22 / 231.78 |
| POST varied | Candidate | 186.28 / 239.66 | 8.21 / 8.42 | 200.27 / 241.71 |
| POST varied | Nano + Rust | 224.37 / 270.82 | 8.07 / 8.14 | 447.99 / 499.82 |

The candidate won Git request p95 against the prior SDK in 37 fixed and 30 varied rounds.
Fixed Git batch p95 rose. Varied POST regressed at p95 for fresh requests and both batches.
The candidate still spends a median 50.69 ms in claims and 66.55 ms in finishes per varied POST batch.

## The shared process reverses some rankings

The [shared fixed](three-fixed.jsonl) and [shared varied](three-vary.jsonl) runs put both Node
clients and the server on one event loop. Fixed Git request p95 rose from 2.28 to 2.30 ms.
Varied Git rose from 2.98 to 3.06 ms. Varied POST batch p95 rose from 248.18 to 255.61 ms.

The first varied POST took a median 14.88 ms on the shared candidate and 5.60 ms on the baseline.
With separate heaps those numbers fell to 4.84 and 4.86 ms. The two runs also differ in server
scheduling, so they cannot isolate garbage collection as the cause.

## Reproduce on Linux

Use Node 26.13.1, Bun 1.4.4, Zig 0.17.1, Binaryen 133 and Rust 1.100.1.
Place the clean Nanocode pin in `../nano` and cache the Rust SDK dependencies first.

```sh
# Build each SDK with its own planner and the pinned competitor offline.
mkdir -p .zig-cache/network
out="$PWD/.zig-cache/network"
git worktree add --detach ../net-base 2b9464f243d4eaefe6832589d18dffc62747f3a3
(cd ../net-base && zig build wasm-net && cp zig-out/bin/zembed-net.wasm "$out/prior.wasm" &&
  bun build bindings/ts/src/lite/index.ts --target=node --outfile="$out/prior.mjs")
git worktree remove ../net-base
zig build wasm-net
bun build bindings/ts/src/lite/index.ts --target=node --outfile="$out/current.mjs"
python3 -B bench/network/nano.py
for mode in vary fixed; do
  taskset -c 3 node bench/network/durable.mjs 60 "$mode" nano >"bench/network/three-$mode.jsonl"
done
for mode in vary fixed; do
  taskset -c 3 node bench/network/durable.mjs 60 "$mode" nano isolated \
    >"bench/network/isolated-$mode.jsonl"
done
```
