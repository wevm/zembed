# 000. Sandbox overview

**A `Sandbox` lets a host share programs and private files while restricting each caller's access and execution limits.**

## Motivation

An agent may need to read a private file and call a price service without changing either.
The host needs to stop that request without closing the workspace or interrupting another caller.

## Design

`Sandbox.create()` returns an owner with JavaScript and private files. The host registers
custom actions at creation. It keeps the owner and delegates a [view](../001-execution/README.md#scope)
to each caller. Views share the files, not a copy of them.

```text
Host -> Sandbox.create({ programs, files, limits }) -> owner
                                                       |
                                     scope({ permissions, programs })
                                                       |
                                                       v
                 fresh cell <- js.exec({ source }) <- view
                      |                                |
                      +--> granted actions <-----------+
                      +--> private files   <-----------+
```

### Programs

- **[JavaScript](../../javascript/000-overview/README.md).** `sandbox.js.exec` runs one module in a fresh cell. Only the owner can drive manual cells or keep a realm across session turns.
- **[Filesystem](../002-volume/README.md#file-surfaces).** `sandbox.fs` reads and changes private files without starting an interpreter. The host can seed `/work` at creation. No path names a host file.
- **[Custom programs](../001-execution/README.md#program-admission).** `program()` registers named actions. Host code and guest JavaScript can call the same action. The handler runs with host authority and must enforce its own policy.

The host owns the agent loop, approvals and external effects. The SDK checks grants and
[limits](../001-execution/README.md#limits), delivers calls and reports results. The standalone
Zig engine and cell also work without `Sandbox`.

### State and lifetime

| State | Lifetime |
| --- | --- |
| Program registrations and views | One owner. Closing it stops active runs and invalidates its views. |
| JavaScript globals | One fresh run or the turns of one [session](../../javascript/018-cells/README.md#session-turns). |
| Private files | One owner by default. A [store](../005-store/README.md) retains published files and edit receipts across claims. |
| [Cell snapshot](../../javascript/015-snapshots/README.md) | The host retains the computation separately from files and external effects. |

`Sandbox.restore` claims a stored workspace. It neither resumes JavaScript nor determines
whether a handler committed an external write. Restoring a cell does not roll back the workspace.

### Proposals

The [shell](../../shell/000-overview/README.md), [Python](../../python/000-overview/README.md),
[live volumes](../002-volume/README.md#live-workspaces) and [execution handoff](../004-handoff/README.md)
describe future behavior. Their models and experiments do not add SDK methods.

## Laws and invariants

- **Authority.** A narrower view cannot add a program, replace a handler or extend a file grant.
- **Isolation.** A fresh run cannot read a preceding run's globals. It can read that run's private writes within its grants.
- **Cancellation.** Stopping one run does not revoke its caller or undo a completed write.
- **Progress.** A paused cell needs another slice. A waiting cell needs settlement or cancellation. Fuel alone cannot make a host callback return.

## Alternatives

An independent workspace per caller requires copies and reconciliation. A mandatory interpreter
adds startup cost to file operations. A shared volume lets a files-only host omit JavaScript.

## Verification

The [SDK examples](../../../README.md#usage) call `market.price` and emit `42`. The
[scope tests](../../../bindings/ts/src/Sandbox.test.ts) distinguish inheritance from an empty grant.
The [delivery experiment](../005-store/dst/order.ts) compares the next edit across native and
Wasm hosts. It does not establish execution recovery.

```sh
# Run the examples and check the five core models separately.
zig build examples
zig build spec trace -Dpackets=execution,volume,files,handoff,store -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"
```

### Performance

Alternate release builds on the same machine, one at a time. Measure cold start, warm calls
and resume with 1, 10 and 50 concurrent sessions. Record p50 and p95 latency, CPU, peak memory,
errors and timeouts per workload and target. Report 95% bootstrap intervals for paired differences.

Measure native bytes, optimized Wasm bytes and separately loaded data for each program mix.
Keep the [standalone budgets](../../../bench/budgets.zon). Check the imports of a files-only build
for interpreter dependencies. A faster workload cannot offset a slower one.

## References

- SDKs: [Zig](../../../src/sdk/root.zig), [Rust](../../../bindings/rust/src/sandbox.rs) and [TypeScript](../../../bindings/ts/src/Sandbox.ts)
- [Execution](../001-execution/README.md) and [private storage](../003-files/README.md#current-private-storage)

### Prior art

[AgentOS](https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/crates/vm-kernel/src/command_registry.rs#L46-L83)
maps names to drivers. Zembed rejects collisions so registration order cannot change authority.

### Research

[A shared workspace for independently loaded interpreters](research/README.md)

[Specs](../../README.md)
