# 010. A durable claim authorizes one network dispatch

**A competing owner or a restart must never repeat a network effect.**

## Motivation

After a crash, the host cannot distinguish a lost request from a lost reply.
Repeating a POST could charge the same order twice.

## Design

The [kernel HTTP contract](../001-kernel/README.md#http-transport) assigns each hop its own
effect ID. Bind that key to the exact input and host binding. The [network commands](programs.md)
describe requests without dispatch authority.

The host claims a hop key and compares request bytes in one atomic operation.
Only the caller that inserts the claim may dispatch. A crash destroys that permission,
even if the caller never sent the request. Recovery starts with another claim.

The SQLite adapters key each hop by owner, exchange ID and hop number. They compare
the exact binding and planner bytes before consulting the remaining quota. A fresh claim
increments `used` and inserts a pending row in one `BEGIN IMMEDIATE` transaction.

Replay reads a committed WAL snapshot without taking the writer lock. A miss grants no rights.
The claimant takes the lock and repeats the lookup before it charges quota. If another owner won
the race, the second lookup returns that row's outcome, uncertainty or conflict.

Both writes keep `synchronous=FULL`. The claim commits before transport starts. The outcome
commits before delivery. A failed rollback cannot authorize replay from an open transaction.
The [ledger comparison](../../../bench/network/ledger.md) measures each path separately.

The transaction requires `used` below both the original owner ceiling and the current
scope ceiling. A refusal inserts nothing. Each committed reservation costs one slot, even
if the process dies before dispatch. Saving an outcome only replaces a matching null value.

## Laws and invariants

Status: pending jxom approval.

- **N1. Owners send at most once per key.** Inv `Once`. Mutation `spec:split`, `code:retry`. Test `sim:../../specs/core/010-network/dst/run`.
- **N2. Only a fresh claim authorizes dispatch.** Inv `FreshOnly`. Mutation `spec:drop`, `code:drop`. Test `sim:../../specs/core/010-network/dst/run`.
- **N3. A matching saved claim delivers the outcome.** Inv `Replay`. Mutation `spec:replay`, `code:replay`. Test `sim:../../specs/core/010-network/dst/run`.
- **N4. An unresolved claim stays uncertain.** Inv `Unresolved`. Mutation `spec:retry`, `code:retry`. Test `sim:../../specs/core/010-network/dst/run`.
- **N5. A different request conflicts.** Inv `Mismatch`. Mutation `spec:alias`, `code:alias`. Test `sim:../../specs/core/010-network/dst/run`.

## Alternatives

A read followed by a separate insert allows two owners to observe an empty row.
An expiring lease also lets another owner repeat a request that the server accepted.

## Verification

[Network.tla](tla/Network.tla) models two owners, two requests and one key.
The [lab](../../../tests/labs/network_lab.zig) replays every edge through
[the decision](../../../src/net/journal.zig). The [simulation](dst/run.zig) explores every
eight-tick schedule. Trace resolves simulation paths from `tests/sim`.

[Network.lean](lean/Network.lean) proves that dispatch grants equal fresh claims in every
finite history. At most one grant follows if the store returns fresh at most once per key.
The checks assume durable storage and do not establish transport delivery.

```sh
# Run the packet with the pinned tools from tools/ci/install.sh.
zig build spec lab mutate trace -Dpackets=network -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim mutants -Dpackets=network
zig build proofs -Dlean="$LEAN"
```

### Exercise the transports

The differential runner compares the native and Wasm plans with curl, wget and Git on loopback.
It indexes a real upload pack and reads the blob in a second repository.
The crash runner kills a process after claim, acceptance and durable save. It also drops
a POST reply and races two processes for one slot. Each restart checks the journal directly.

```sh
# Build both planners and run the loopback comparisons on Linux.
zig build wasm-net
zig build-lib -dynamic src/net/bridge.zig -femit-bin=zig-out/libznet.so
bun tests/network/differential.mjs
zig build fuzz-network --fuzz=10K
zig build test:crash test:rust:wasm test:sdk:conformance
```

The [kernel adapter](../../../src/net/kernel.zig) drives network programs through `Job.next` and `submit`.
Tag 4 requires a live scope, absolute deadline and stable invocation ID. Portable jobs refuse it.
Each direction takes at most one third of the remaining job I/O and at most 65,524 bytes.
The owner charges each fresh dispatch against one counter across jobs, scopes and guest calls.

```sh
# Exercise the kernel adapter and the public Zig SDK.
zig build test-native examples
```

### Compare a live host with a pinned shell

The [loopback comparison](../../../bench/network/matched.md) runs a reference shell and
`Os.net.request` against local fixtures. The SDK host grants only `local.test` and uses SQLite.
Both transports map the logical HTTPS origin to loopback without DNS or credentials.

The [hop test](../../../tests/network/hops.ts) checks HEAD metadata, a wget header and binary PUT.
The SDK also follows a 307, charges both bodies, refuses short budgets and times out a withheld reply.
Reopening the journal preserves eight reservations and sends nothing.

The [remote test](../../../tests/network/remote.mjs) captures four exchanges from a clone and push.
The SDK sends the same packets to a second Git repository. Both repositories publish the same ref.
The reference shell owns negotiation and checkout. The SDK owns only the HTTP exchanges.

The [negotiation test](../../../tests/network/negotiate.mjs) runs an independent Git v0 client
through a loopback proxy and the SDK. It compares the requested commit, checkout and push with
Nanocode. A second Git client repeats the operation from SQLite without contacting the backend.

The [cancellation test](../../../tests/network/cancel.ts) uses TLS. It aborts after the server accepts
a binary POST or publishes a Git tag. Each socket closes before the owner exits. A new owner reports
`uncertain` without a second send, even with one unused reservation.

```sh
# Prepare the sibling checkout and reference binary as in bench/network/matched.md.
zig build wasm-net
python3 bench/network/build.py
node --import ./bindings/ts/scripts/resolve.ts tests/network/hops.ts
node --import ./bindings/ts/scripts/resolve.ts tests/network/remote.mjs
node --import ./bindings/ts/scripts/resolve.ts tests/network/negotiate.mjs
node --import ./bindings/ts/scripts/resolve.ts tests/network/cancel.ts
```

### Reopen the same SQLite file in three hosts

The Zig program leaves a binary response, a timeout and a pending claim. Rust and
TypeScript replay those rows and refuse a fourth dispatch. The test uses the module
arguments from `sdk-store` to link the native SDK without changing the shared build graph.

The [native comparison](../../../tests/network/native.mjs) sends the same 32 KiB POST and Git
discovery, upload and push through Zig and Rust. Each pushes a pack into an empty repository.
The other native SDK and TypeScript reopen each journal while another writer holds uncommitted changes.

```sh
# Run from the repository root after staging the TypeScript Wasm images.
zig build sdk-store --verbose >zig-out/sdk-store.log 2>&1
modules=$(sed -n 's|^.*build-exe -lsqlite3 .* -Mroot=tests/sdk/store.zig \(.*\) -lc --cache-dir .*|\1|p' zig-out/sdk-store.log)
zig build-exe -lc -lsqlite3 --dep sdk -Mroot=tests/network/sqlite.zig $modules \
  -femit-bin=zig-out/bin/network-sqlite
export ZEMBED_NET_ZIG_DB="$PWD/$(mktemp -d zig-out/network.XXXXXX)/journal.db"
zig-out/bin/network-sqlite "$ZEMBED_NET_ZIG_DB"
cargo test --locked --features sqlite --test network -- --include-ignored
node --import ./bindings/ts/scripts/resolve.ts tests/network/reopen.ts "$ZEMBED_NET_ZIG_DB"
node --import ./bindings/ts/scripts/resolve.ts tests/network/crash.ts
sh tests/network/native.sh
```

### Run Nanocode's Git seeds through the Rust SDK

The [driver](../../../tests/network/gate.rs) runs seeds 0 through 199 directly and through the SDK.
It compares each trace digest and all Git counters. The [launcher](../../../bench/network/gate.py)
wraps one call in a temporary copy of the pinned `gitremote.rs`. The judge and server stay intact.

The simulator negotiates each operation. The driver maps its HTTP origin to `https://sim.test`
and keeps synthetic challenge headers inside the simulator. Only an approved SDK hop with matching
method, path and bytes can invoke the in-memory server. No socket or real credential enters this gate.

Each of 3,483 exchanges commits one outcome and replays it once. A second dispatch fails the check.
The driver compares each response with the SDK result before the simulator consumes it.
The direct judge also catches all ten Git mutations over 200 seeds each, as in Nanocode's
[canary table](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode-sim/cfo.sh#L210-L219).

```sh
# Use the pinned sibling checkout and cached Rust dependencies from the checks above.
python3 -B bench/network/gate.py
```

The [standalone judges](../../../bench/network/seeds.md) also run Nanocode's Git and workspace
crash simulations without an SDK. Only the Git comparison above routes sends through zembed.

## References

The [handoff protocol](../004-handoff/README.md#automatic-checkpoints) defines when the host
records an effect and its outcome.

Nanocode [Fetch at 3bd6e6f9](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/fetch.rs#L4-L38)
passes a byte limit, timeout and redirect policy to the host. Its interface specifies no
durable effect ID or send counter. This comparison concerns the contract, not host speed.

Nanocode's [Git crash simulation](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode-sim/src/workspacecrash.rs#L2449-L2517)
repeats a push and checks ref convergence. This adapter transports individual packets
and refuses to repeat an uncertain dispatch. It does not implement ref negotiation.
