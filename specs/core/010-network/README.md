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
The crash runner kills a process after acceptance and after the durable save.

```sh
# Build both planners and run the loopback comparisons on Linux.
zig build wasm-net
zig build-lib -dynamic src/net/bridge.zig -femit-bin=zig-out/libznet.so
bun tests/network/differential.mjs
zig build fuzz-network --fuzz=10K
zig build test:crash test:rust:wasm test:sdk:conformance
```

The [kernel adapter](../../../src/net/kernel.zig) targets `os/jobs` at `8a84bbb0`.
Pass the scoped handle, absolute deadline and stable invocation ID to `submit` after `Job.next`.
The registry alone can only drain a reply. Input and output each fit 65,524 bytes.

```sh
# Point JOBS at a separate checkout of the kernel revision.
zig test --dep kernel --dep sdk --dep net_kernel -Mroot=tests/net_kernel.zig \
  -Mkernel="$JOBS/src/kernel/root.zig" -Mnet_kernel=src/net/kernel.zig \
  --dep backend --dep files --dep network -Msdk=src/sdk/root.zig \
  -Mfiles=src/files/volume.zig -Mnetwork=src/net/root.zig \
  --dep js --dep cellrun -Mbackend=src/cell/cell.zig \
  -Mjs=src/zembed.zig -Mcellrun=src/cell/cellrun.zig
```

## References

The [handoff protocol](../004-handoff/README.md#automatic-checkpoints) defines when the host
records an effect and its outcome.
