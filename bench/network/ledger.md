# A committed hop needs no writer lock

With another writer active, the baseline returned `uncertain` after 5,010 ms for a saved reply.
The candidate returned the committed advertisement in 0.12 ms. Neither contacted the server.
This probe holds the lock across one replay in each client, then rolls back the competing write.

The [runner](ledger.mjs) alternates two Node SDK bundles on one Linux CPU for 60 paired rounds.
Each batch sends 50 Git discovery requests over loopback and replays each 20 times.
It checks every body, the server's dispatch count and the final SQLite allowance.

## Replay improves at the median, not the tail

The [samples](ledger.jsonl) report milliseconds per batch. The table uses the median and rank 57
of 60 for p95. Callback rows count time inside the real SQLite adapter, including the promise wait.
The SDK rows include those callbacks, policy, planning and response handling.

| Work per batch | cb42f62 median / p95 | Candidate median / p95 | Candidate wins |
| --- | ---: | ---: | ---: |
| 1,000 saved claims | 28.68 / 42.39 | 25.74 / 47.13 | 37/60 |
| 1,000 SDK replays | 77.84 / 105.52 | 69.35 / 120.45 | 38/60 |
| 50 fresh claims | 35.14 / 44.13 | 34.62 / 43.88 | 35/60 |
| 50 finishes | 37.78 / 50.30 | 36.96 / 47.81 | 37/60 |
| 50 SDK sends | 122.08 / 160.19 | 120.97 / 181.75 | 29/60 |

The snapshot avoids a write transaction on hits. Misses cost an extra lookup before the locked
check. Both arms commit the reservation and response separately with `synchronous=FULL` in WAL mode.
These samples show no consistent fresh-send gain. A separate simulator shared the orb.

## Reproduce on Linux

Use Node 26.13.1, Bun 1.4.4, Zig 0.17.1 and Binaryen 133. Run from the checkout root.
The [network checks](../../specs/core/010-network/README.md) cover native replay and crash recovery.

```sh
# Build both clients against one planner. Use an available CPU for the paired run.
zig build wasm-net
mkdir -p .zig-cache/network
out="$PWD/.zig-cache/network"
git worktree add --detach ../ledger-base cb42f62f72acd5d1a55f051bde17154ac846be02
(cd ../ledger-base && bun build bindings/ts/src/lite/index.ts --target=node --outfile="$out/prior.mjs")
git worktree remove ../ledger-base
bun build bindings/ts/src/lite/index.ts --target=node --outfile="$out/current.mjs"
taskset -c 3 node bench/network/ledger.mjs >bench/network/ledger.jsonl
```
