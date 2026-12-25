# 006. Host ABI

**One Zig core owns the runtime, and each SDK drives it by step and settle across a C ABI.**

The core holds admission, grants, budgets, the run driver, sessions, cells and files. Each SDK
adapts its language to the core and runs only the user's code and the host's effects.

## Motivation

The TypeScript, Rust and Zig SDKs each reimplement the same driver over the engine's ABI.
A rule written three times drifts, and parity cases catch the drift only after it ships.

The core must run natively and in single-threaded Wasm. It cannot block, read a clock or start
a thread. It also cannot await a host's async handler, so the host must report each result.

## Design

### Jobs

A job is one fresh run, cell, session turn or `invoke`. A nested `js.exec` call runs a child
job inside its parent. The host sees only the root, since a child's host calls surface there.

```text
  host adapter                       core
  ------------                       ----
  zembed_step(job) ----------------> run internal calls: fs, sh, js.exec
                                     report each new host call once
  <--- work: tool 7, timer 9 ------- return when only host work remains
  run handler 7, sleep for timer 9
  zembed_settle(job, 7, json) -----> wake the call's job and step again
```

### Work

A work item is a host tool call, a `fetch` hop or a timer. Each has a token, unique within its
runtime. The host settles a token once with a JSON value or a rejection message.

A step also returns after a fuel slice, so the host can cancel or yield between slices.
Synchronous sources stay callbacks: the clock, random numbers, sync tools and fs backends.

### Manual cells

`zembed_job_state` returns every pending call in issue order. It leaves the job's cursor alone.
One consumer per job can read `zembed_job_delta` after each resolve, reject or proceed instead.
The core advances the cursor only after a successful write.

Without `removed`, replace all slots with `pending`. Otherwise retire the zero-based slots in
`removed` without shifting survivors, then append `pending`. Replace all other fields each time.
For example, retiring slot 1 of `[a,b,c]` and appending `d` leaves `c` at 2 and `d` at 3.

The first report, a skipped step, compaction, multiple realms, idle and termination all return
full lists. The cursor stays out of snapshots. A restore starts with a full list and never
dispatches a call just to reconstruct it.

### Codes

`src/abi/contract.zon` holds every code, name and bound the SDKs share. `zig build abi` writes
`include/zembed.h` and each SDK's table from it. `zig build abi-check` fails on a stale table.

| Table | Readers |
| --- | --- |
| File statuses, operations and backend replies | `src/abi/exports.zig`, every SDK's file calls |
| Cell states and limit names | every SDK's run results |
| Defaults, bounds, libraries, events, reserved names | every SDK's admission |

## Laws and invariants

H identifies a law of the host ABI. The model covers a root job, one child and three calls
under a shared budget of two calls. Its lab and code mutations land with the core.

- **H1. Every host call appears in exactly one step's work.** Inv `Once`. Mutation `spec:dup`.
- **H2. A step returns with every new host call reported.** Inv `Reported`. Mutation `spec:drop`.
- **H3. A token settles at most once.** Inv `SettledOnce`. Mutation `spec:twice`.
- **H4. Cancel ends every open call of the job and its descendants.** Inv `Stopped`. Mutation `spec:orphan`.
- **H5. A step returns only when no internal call can progress.** Inv `Quiet`. Mutation `spec:early`.
- **H6. A snapshot never holds a running child.** Inv `Clean`. Mutation `spec:busy`.
- **H7. Calls across the whole job tree share one budget.** Inv `Budget`. Mutation `spec:local`.

## Alternatives

One copy of the driver per SDK keeps each host idiomatic but repeats every rule. A blocking
callback for each async action fails in Wasm, which cannot wait. Binary event records would
save one parse per step but add a codec in every language. JSON events match today's reports.

## Verification

[Abi.tla](tla/Abi.tla) models the protocol. The [witnesses](tla/check.tsv) require a child's
host call, a cancelled child call and a snapshot to be reachable. Each law has a mutation
config that TLC must reject by that law's invariant.

```sh
# Check the model's verdicts and the law links. The packet has no lab yet.
zig build spec trace -Dpackets=abi -Dtla2tools="$TLA2TOOLS_JAR"
zig build abi-check
# Bound the bytes per answer and compare delivery orders across the SDKs.
zig build test-abi test:sdk:conformance
```

## References

- [Contract](../../../src/abi/contract.zon) and [generator](../../../tools/abi.zig)
- [Runtime execution](../001-execution/README.md) and [cell driver](../../../src/cell/cellrun.zig)
