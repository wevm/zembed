# Binary POST and Git discovery

The [SDK client](sdk.mjs) runs scoped `Os.net.request` calls on Node with the shipped Wasm
planner and a fresh SQLite journal. The [reference binary](reference.rs) runs Nanocode's actual
shell and patched `git_remote` through a loopback `Fetch` implementation.

The two hosts perform different work. Nanocode parses shell source but has no send journal here.
The SDK accepts argument vectors, checks policy and commits twice per exchange with WAL and
`synchronous=FULL`. Only the baseline and candidate SDK rows isolate a planner change.

## Workloads

- **POST.** Curl reads 32,768 bytes from stdin, all byte values in order 128 times. The server
  checks every byte and echoes the body. Nanocode adds a user agent and form content type.
- **Git.** `git ls-remote --heads` reads a real v0 advertisement with HEAD, a branch and a tag.
  Nanocode prints the refs. The SDK returns packets, so the client selects heads inside the timer.
  Git supplies the expected output independently. The SDK adds an Accept field and omits the agent.
- **Transport.** Both clients map `https://local.test` to plain HTTP/1.1 on IPv4 loopback.
  The server closes every connection. No workload uses external DNS, credentials or the internet.

The [runner](matched.mjs) checks each method, target, body, dispatch count, exit and stdout.
It then reopens each SDK database and checks quota use, hop numbers, statuses and saved bytes.
Any failure stops the run. A partial run cannot support a ranking.

## Binary POST costs less, Git shows no consistent gain

The [raw run](matched.jsonl) covers 432 batches and 8,784 exchanges on one Linux x86_64 orb.
Each workload rotates all six orders over 24 rounds. The table shows batches of 50 operations.
Times use milliseconds and nearest ranks 12 and 23 for p50 and p95.

| Workload | Client | Loop p50/p95 | Wall p50 | Warm per call p50 | CPU p50 | Peak KiB p50 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| POST | Nanocode | 19.86/25.67 | 21.88 | 0.38 | 14.02 | 6,656 |
| POST | SDK f62e7a5 | 260.51/304.92 | 350.93 | 4.89 | 362.50 | 87,952 |
| POST | SDK candidate | 242.14/288.75 | 335.06 | 4.53 | 345.43 | 87,504 |
| Git | Nanocode | 12.59/17.30 | 14.55 | 0.24 | 8.82 | 7,312 |
| Git | SDK f62e7a5 | 156.94/184.88 | 234.73 | 2.68 | 207.27 | 74,004 |
| Git | SDK candidate | 150.85/195.84 | 233.29 | 2.72 | 209.13 | 74,068 |

Wall includes spawn through exit. Warm divides loop time after the first call by 49.
CPU and peak memory cover the client alone. Both SDKs retain 6,656,000 bytes for POST and
241,664 bytes for Git in SQLite after close.

The candidate wins 18 of 24 paired POST loops and 12 of 24 Git loops. Git p95 rises.
Neither SDK approaches Nanocode on these fixtures. The SDK retains policy checks and durable
claims, so the gap includes more than planner time.

Separate [V8 profiles](profile.jsonl) alternate baseline, candidate, candidate and baseline.
Each image runs 500 POSTs across two processes at a 100 µs sample interval. Wasm self hits fall
from 1,726 to 835. The candidate spends 4,361 of 11,019 samples in `claim` and `finish`.

The planner checks hex pairs through a digit table and reserves one contiguous output slice.
The Wasm grows from 63,215 to 63,336 bytes. Journal bytes and the two commits stay unchanged.

## Reproduce

Use Linux, Zig 0.17.1, Binaryen 133, Rust 1.100.1, Node 26.13.1, Bun 1.4.4, Python 3 and Git.
Place a clean [Nanocode checkout](https://github.com/nanocodexyz/nanocode/tree/3bd6e6f9)
at `../nano`. Cargo builds offline from its vendored sources. Bun bundles the SDK before timing.

```sh
# Build the baseline in an isolated worktree and keep the current host for both SDK arms.
git worktree add --detach ../network-base f62e7a535db7ddff83ef9de90bb175ba6be46ebc
(cd ../network-base && zig build wasm-net)
python3 bench/network/build.py
cp ../network-base/zig-out/bin/zembed-net.wasm .zig-cache/network/base.wasm
git worktree remove ../network-base
zig build wasm-net
zig build-exe bench/network/measure.zig -O ReleaseSafe -femit-bin=.zig-cache/network/meter
node bench/network/matched.mjs 24 .zig-cache/network/base.wasm > bench/network/matched.jsonl
node bench/network/profile.mjs .zig-cache/network/base.wasm > bench/network/profile.jsonl
```

The [network checks](../../specs/core/010-network/README.md#compare-a-live-host-with-a-pinned-shell)
also cover clone and push packets, cancellation after acceptance, redirects and timeout recovery.
They do not time a checkout, implement Git negotiation in the SDK or run the full seeded simulator.
