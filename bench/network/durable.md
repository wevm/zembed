# Repeated plans speed up replay and binary sends

The [paired run](durable.jsonl) compares the Node SDK at `e470039` with one immutable plan
per machine. Both clients run the same Wasm, scoped policy, deadlines, transport and SQLite
journal. Both commit a claim before dispatch and an outcome before delivery with WAL and FULL sync.

The [runner](durable.mjs) alternates order across 60 pairs per workload on one Linux CPU.
Each fresh batch sends 50 distinct IDs. Each replay batch reads those IDs five times after
quota exhaustion. The fixture checks every body and rejects extra sends.

The [Nanocode comparison](matched.md) describes the loopback Git advertisement and 32 KiB
binary echo. Here both arms call `Os.net.request` and verify replies outside the timer.
Nanocode's standalone shell has no equivalent journal and does not enter this ranking.

## Replays improve even when every plan changes

Times show the median and nearest-rank p95 (rank 57) of 60 batches in milliseconds.
The [control](vary.jsonl) subtracts the ID from the response limit to force a new plan each time.
The limit always exceeds the actual response size.

| Plan | Batch | e470039 | Candidate | Wins |
| --- | --- | ---: | ---: | ---: |
| Repeated | Git fresh | 107.94 / 161.22 | 106.48 / 144.55 | 37/60 |
| Repeated | Git replay | 15.64 / 24.73 | 8.96 / 19.30 | 59/60 |
| Repeated | POST fresh | 181.17 / 236.82 | 159.78 / 205.90 | 40/60 |
| Repeated | POST replay | 222.46 / 254.32 | 128.81 / 150.46 | 60/60 |
| Varied | Git fresh | 102.85 / 134.73 | 101.81 / 151.81 | 28/60 |
| Varied | Git replay | 14.94 / 28.19 | 11.98 / 22.14 | 50/60 |
| Varied | POST fresh | 199.79 / 235.96 | 192.73 / 248.97 | 34/60 |
| Varied | POST replay | 225.49 / 250.57 | 204.10 / 224.69 | 57/60 |

Fresh Git shows no consistent gain. Both varied fresh tails regress. Batch p95 differs from
the median within-batch request p95, which rises from 2.87 to 3.07 ms for repeated fresh Git.
Repeated fresh POST improves from 8.12 to 7.55 ms on that measure.

## The journal still dominates fresh Git

A four-round Node `--cpu-prof` control with two baseline bundles attributed 598 of 4,552
self samples to Wasm. The SDK `claim` and `finish` callbacks accounted for 1,628 samples.
In the repeated Git candidate, the median claim and finish totals reach 33.27 and 34.94 ms.

The planner compares all serialized inputs, including grants, byte limits, bodies and prior hops.
One machine retains at most 262,144 UTF-16 code units across the input and output.
Each hit parses a new object, claims again and decodes upload bytes only for a fresh claim.

## Reproduce on Linux

Use Zig 0.17.1, Binaryen 133, Bun 1.4.4 and Node 26.13.1. The raw rows include SHA-256 hashes.

```sh
# Build the same planner and two SDK bundles, then run sequentially.
zig build wasm-net
mkdir -p .zig-cache/network
out="$PWD/.zig-cache/network"
git worktree add --detach ../net-base e470039440fc18501aba3b915a482b7121941c51
(cd ../net-base && bun build bindings/ts/src/lite/index.ts --target=node --outfile="$out/prior.mjs")
git worktree remove ../net-base
bun build bindings/ts/src/lite/index.ts --target=node --outfile="$out/current.mjs"
taskset -c 3 node bench/network/durable.mjs 60 >bench/network/durable.jsonl
taskset -c 3 node bench/network/durable.mjs 60 vary >bench/network/vary.jsonl
```
