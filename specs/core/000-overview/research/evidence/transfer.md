# A saved reply and a fresh read answer different questions

A JavaScript wait cannot establish whether Python wrote the log. After a peer appends `B`, the
log cannot establish which bytes the original caller received. Keep the receipt apart from both.

```text
Wait 1: calculate() -> jq, sort, Python append, cat -> log 42
                                                      |
                              kill SDK and host <-----+
                              peer appends B -> log 42B
                              |
Recovery decision             +-- exact receipt 42 -> read() -> 42/42B
                              +-- absent or foreign -> uncertain, log 42B
Rejected control              +-- rerun script -> 42B42/42B42
```

## The host owns dispatch and recovery

The [gate](../../../../../tests/sdk/transfer.ts) extends the
[in-process example](../../../../../tests/sdk/examples/programs.zig). JavaScript requests one calculation.
The [Zig](../../../../../tests/sdk/transfer-worker.zig),
[Rust](../../../../../tests/sdk/transfer-rust/src/bin/transfer-worker.rs) and
[TypeScript](../../../../../tests/sdk/transfer-worker.ts) workers run the same
[shell pipeline](../../../../../tests/sdk/transfer.sh) and [Python script](../../../../../tests/sdk/transfer.py).

The worker checks `11\n31\n` before Python appends their sum without a newline. Input redirection
follows the example. The shell does not launch a host utility or a host Python interpreter.

1. Save the job, exact wait and identity before dispatch. Bind the receipt to the job, provider,
   workspace, input, source, budget, waiter and snapshot digest. Check the call arguments too.
2. Record the dispatch. Publish the log and receipt separately to model an external effect.
   Never infer an answer from a file or retry an unresolved dispatch.
3. Check current access before disclosing a receipt or terminal result. Restore the original image
   under the intersection of saved and current grants. Rebind providers outside the snapshot.
4. Resolve the saved call without another dispatch. Commit the next wait as the delivery cursor.
   Read the current log only after JavaScript asks. Save the terminal result before returning it.

The host uses one SQLite database per job and one owner at a time. Each insert commits before
the next cut. The SDK process signals the checkpoint length and stays alive. The host verifies
its death by `SIGKILL`, then kills itself with the database open.

The test host persists only the log bytes from `cat` and seeds each new worker with those bytes.
It models a surviving external workspace, not a persistent SDK volume. The append cut follows
publication of the worker result as file content, before the host records a reply.

The source SDK runs the calculation and returns `cat log`. The destination SDK appends `B`,
reads the current log and runs the deliberate replay. Each worker restricts the final `cat`
to a read-only scope. TypeScript runs these programs on Wasm.

Only JavaScript checkpoints move between SDKs. This experiment does not restore shell or Python
frames, race owners, test eviction or exercise a durable jobs API.
Production takeover requires [fencing](../../../005-store/README.md) and authenticated storage.

## Evidence

The [raw transcript](transfer.jsonl) covers five schedules on all nine ordered pairs of Zig,
Rust and TypeScript on Wasm. With [snapshot 13][base], `from` and `to` select both the cell
driver and the program worker. Each driver checks pending calls, event counts and the final state.
The second recovery reads the terminal row. A revoked reader receives no answer.

`strace -f -e trace=execve node tests/sdk/transfer.ts` recorded 15 calculations, three deliberate
replays, 15 peer appends and nine reads per SDK. The authority probes added one Zig check and
one Wasm calculation. Only Node and the four native driver and worker binaries ran.

| Schedule | Pairs | Dispatches per job | Saved deliveries | Result | Final log |
| --- | ---: | ---: | ---: | --- | --- |
| Receipt before death | 9 | 1 | 1 | `42/42B` | `42B` |
| Append without receipt | 9 | 1 | 0 | `uncertain` | `42B` |
| Same wait in another job | 9 | 1 | 0 | `uncertain` | `42B` |
| Second death at the read wait, then peer append | 9 | 1 | 1 | `42/42B` | `42B` |
| Deliberate replay | 9 | 2 | 1 | `42B42/42B42` | `42B42` |

The missing and foreign receipts cause an actual promise rejection. The drivers require
`Error: uncertain`, no events and no pending call. The replay control must fail the saved
answer check and reproduce both duplicate values.

The authority probe removes a registered callback and denies its return through a nested scope.
It checks denied writes through files, shell and Python, isolated globals, an empty shell
environment, absent host paths and commands, and fuel and memory ceilings.

All three producers checkpoint under 100,000 fuel. Wasm restores on a more generous owner.
The 30,000-iteration loop fits alone before the wait or after the promise job. Both together
exhaust fuel. A refill would let both finish.

The [snapshot writer](../../../../../src/snapshot.zig) records `fuel` after the cell prefix,
header, six counters and exception. The table reads that little-endian `u64` at byte 54 at
the first wait. `fuel_overdraft` at byte 62 stays zero.

| Producer | Zero iterations | 24,000 | 30,000 | Fuel per iteration |
| --- | ---: | ---: | ---: | ---: |
| Zig at `9b62364`, snapshot 11 | 99,920 | 27,920 | 9,920 | 3 |
| Zig, Rust and Wasm at `7e0d00c`, snapshot 13 | 99,917 | 51,917 | 39,917 | 2 |

Two 24,000-iteration loops now cost only 96,000 fuel. The original control returned `1` on
`ff7c136` without a refill. Two 30,000-iteration loops exceed the ceiling at either rate.

The [handoff contract](../../../004-handoff/README.md) separates dispatch from delivery.
[RFC 8881 §2.10.6.5][replay] describes the related problem of matching a request to a saved reply.
The [router][router] also distinguishes recovery from resending a call. This study runs no router.

### The original cold measurements include the runtime

These measurements describe [f119807][original], with a single Zig worker. They do not measure
the three workers or the snapshot 13 images.

The [sampler](../../../../../tests/sdk/transfer-metrics.ts) rotates the three hosts on one
four-vCPU Intel Xeon guest. Each reader receives the same bytes per round. Start includes
snapshot output. Resume includes both answers but excludes SQLite, the worker and the kill.

The [63 raw samples](transfer-metrics.json) cover nine rounds after one warmup. Each pair runs
three times. Wall time uses nearest rank, so p95 equals the maximum. CPU sums user and system
time. Peak RSS includes the runtime. No sample failed or timed out.

| Process | Wall p50 µs | Wall p95 µs | CPU p50 µs | Max RSS KiB |
| --- | ---: | ---: | ---: | ---: |
| Zig start | 1,509 | 2,134 | 1,400 | 3,348 |
| Rust start | 2,101 | 2,324 | 1,998 | 5,300 |
| Node and Wasm start | 122,415 | 131,318 | 157,556 | 84,620 |
| Zig resume | 2,139 | 3,471 | 2,067 | 3,104 |
| Rust resume | 2,706 | 3,690 | 2,629 | 5,144 |
| Node and Wasm resume | 126,769 | 149,823 | 163,390 | 84,936 |
| Zig worker | 4,428 | 4,703 | 4,338 | 9,748 |

The native Zig and Rust drivers weigh 2,495,848 and 3,313,984 bytes. The worker weighs
2,946,920 bytes. The optimized JavaScript module weighs 778,911 bytes before compression.
The Node rows include startup, compilation and the TypeScript driver.

The guest exposes a timestamp counter but no CPU performance counters. TSC ticks measure
elapsed reference time. `perf` reported unsupported cycles and instructions. This sample
cannot qualify a release without warm runs, concurrent sessions and paired confidence intervals.

### Reproduce from the repository root

Use Zig 0.17.1, Binaryen 133, Rust 1.100.1, Node 26.13.1 and pnpm 12.18.0 on Linux.
`zig build test:sdk:transfer` builds and runs the gate alone. `zig build test:crash` also runs
the other crash checks. For a standalone build, keep output outside `tests` because `tidy`
reads that tree.

```sh
# Build the three drivers and their program workers.
zig build --build-file tests/sdk/transfer/build.zig --cache-dir "$PWD/.zig-cache/transfer" \
  -Doptimize=ReleaseSafe --prefix "$PWD/zig-out"
cargo build --locked --release --manifest-path tests/sdk/transfer-rust/Cargo.toml --target-dir target
zig build wasm
pnpm -C bindings/ts install --frozen-lockfile
pnpm -C bindings/ts exec tsc --ignoreConfig --module nodenext --target esnext --outDir dist \
  --rootDir src --skipLibCheck --strict --exactOptionalPropertyTypes --types node --declaration \
  src/lite/index.ts src/programs/index.ts
cp zig-out/bin/zembed-{cell,fs,sh,python,jobs}.wasm bindings/ts/dist/internal/
node tests/sdk/transfer.ts
```

[base]: https://github.com/wevm/zembed/commit/ff7c1366acb8ce121ceaf430d9b0076c07f1cd61
[original]: https://github.com/wevm/zembed/commit/f1198077cb9c64540ace606e9a783e228561aafb
[replay]: https://www.rfc-editor.org/rfc/rfc8881.html#section-2.10.6.5
[router]: https://github.com/jxom/nanocode/blob/adb7ffd09f9bc3c82163f2e4d1264dde8f927c9e/crates/runtime/hands/src/router.rs#L281-L305
