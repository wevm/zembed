# 001. Sandbox execution

**An owner installs tools, a view narrows access and a fresh JavaScript run returns one result under the caller's limits.**

## Motivation

A caller may run JavaScript without access to every registered action. A handler may call
another action on behalf of that caller. Neither path may recover a grant that the caller lacks.
A late reply must not settle an unrelated request.

## Design

### Tool admission

`Sandbox.create()` installs `javascript()` and `fs()`. An explicit registration replaces the
matching default. `zembed/lite` installs only the listed tools. A files-only host needs no
interpreter image. Reject duplicate registrations and names that collide with built-in methods.

`tool({ name: 'market', actions: { price: () => 21 } })` registers `market.price`.
Host code calls `sandbox.market.price()`, and guest JavaScript calls `tools.market.price()`. Check every name in a guest batch
before invoking the first handler. Separate actions into distinct tools if they need different grants.

A handler accepts JSON input and returns a JSON value. Its invocation supplies a call ID,
cancellation and access to the caller's permitted actions. Nested calls share the outer budget.
The handler must validate inputs and enforce policy on any host resources it uses directly.

```text
owner.scope(options) -> view.scope(options) -> narrower view
                           |
                           +-- js.exec(source, { tools, limits })
                                |
                                +-- reject invalid request -> host error
                                +-- fresh cell -> granted calls -> result
```

### Scope

Omission inherits the parent setting. Explicit tool names and file grants replace their
respective sets. Reject expansion rather than silently adding access. A scope never installs
handlers. A view cannot close the owner, drive manual cells or create sessions.

| Option | Scope | Fresh run |
| --- | --- | --- |
| `tools` | Select installed names, including `js`, `fs` and custom names. `[]` denies all. | Select a subset for this call only. Running JavaScript requires `js`. |
| `permissions` | Restrict private `read` and `write` roots independently. `{}` grants neither. | Use the view's grants. |
| `cwd` | Resolve relative names from this private directory, initially `/work`. A directory grants no access. | Use the view's directory. |
| `limits` | Lower each ceiling independently. | Lower either ceiling without changing the view. |

`capabilities` reports effective `languages`, custom `tools` and `limits`. With `fs`, it also
reports `cwd` and `permissions`. Without `fs`, it omits both. Changing caller input after creation
must not change the grants.

Guest `tools.fs.readText({ path })` returns only `text` and `truncated`.
`tools.fs.writeText({ path, text })` returns only `status`. The host retains the richer
[file references](../002-volume/README.md#file-surfaces) for guarded edits.

### JavaScript sessions

`sandbox.js.exec(source)` starts with fresh globals. It accepts erasable TypeScript by
default. `javascript({ typescript: false })` disables it. Manual cells and session turns require
`language: 'ts'` for TypeScript.

`sandbox.js.session.create()` keeps one realm across [sequential turns](../../javascript/018-cells/README.md#session-turns).
`sandbox.js.spawn` and `session.spawn` return manual cells. The host calls `proceed` on a pause
and settles pending calls with `resolve` or `reject`. Manual settlement uses `tools`, not tool registration.

`sandbox.js.restore` restores an independent cell. `sandbox.js.session.restore` restores an idle,
paused or waiting session. An unfinished turn appears as `session.current` without dispatch.
Reject another turn with `busy` until it ends. A snapshot grants no new [authority](../../javascript/032-sandbox/README.md).

### Nested JavaScript

Pass the source string first to `exec` and `spawn`. TypeScript accepts optional settings second.
Zig requires the second argument. Rust uses `exec_with` and `spawn_with` for explicit options.

At a wait, a guest can call `tools.js.exec(source, options)`, and a handler `sandbox.js.exec` on its scoped sandbox.
Start a separate cell. Never enter a live VM from a synchronous callback. Keep the private volume,
effective grants and cancellation ancestry. Deliver the child's receipt only to its immediate caller.

Count each child as one call and one level. Share the 16 MiB output allowance across the tree.
Each parked cell keeps its occupied heap and a 64 KiB emergency reserve. A child needs at least
2 MiB free within every ancestor's heap ceiling. The ceiling excludes host buffers and VM stacks.

A child borrows at most half the available fuel at admission, subject to its own ceiling.
The parent keeps the rest for settlement and concurrent work. Return unspent fuel when the last
reference closes. Never restore fuel that a failed or cancelled child spent.

Shell and Python runs that a cell starts follow the same loan and count as one level each.
The [budget chapter](../011-budget/README.md) states the rule and its laws.

### Cancellation

| Operation | Boundary |
| --- | --- |
| Cancel a fresh run | Stop that run before dispatch, between slices or at a wait. Leave the caller available for another run. |
| `view.revoke()` | Stop work through that view and its descendants. Reject later use. Preserve the owner and sibling views. |
| `session.close()` | Invalidate that session and its current turn. |
| `sandbox.close()` | Stop active runs and invalidate all views, sessions and cells. Repeated close has no effect. |

TypeScript accepts an `AbortSignal`, Rust a cancellation future and Zig cancellation of the
`Io` task. Zig may propagate `error.Canceled`. A cancelled TypeScript `session.exec` rejects
with the abort reason rather than returning a fresh-run result.

Revoking a view twice has no further effect. Cancellation cannot undo a completed write.
A handler must cooperate with cancellation. Its slot stays occupied until the handler settles.
Do not use a late reply to resume a different call or infer that retry is safe.

### Limits

Fresh runs accept exact positive fuel, initially 100,000,000 units and at most 10,000,000,000.
`memoryBytes` bounds the guest heap, initially 64 MiB and at least 2 MiB. Neither limit bounds
host memory or elapsed time. A wait or slice does not replenish fuel.

Manual cells and sessions round down to intervals of 10,000 fuel and require at least 20,000.
[JavaScript limits](../../javascript/032-sandbox/README.md#account-for-limits) describe the conversion.

One invocation tree permits 256 calls, 16 levels and 64 MiB of JSON inputs and replies.
An owner admits at most 256 concurrent handlers across its views. A further call fails with
`limit`. Completing a handler releases its slot, not its charges.

### Results

Reject invalid options, denied admission, invalid limits and closed handles as host errors.
An admitted `js.exec` reports ordered text and image output and one of these statuses.
The host reads the status, not diagnostic text.

| Status | Detail |
| --- | --- |
| `exited` | Success with `code: 0`. |
| `failed` | `reason` distinguishes `guest` from `permission-denied`. |
| `limited` | `limit` names `fuel`, `memoryBytes`, `operations` or `outputBytes`. |
| `cancelled` | Cancellation stopped this run. |

## Laws and invariants

K identifies a law of the execution model. K1 models the scope rule for each grant set.
K2 through K7 concern a [proposed pipeline](../../shell/000-overview/README.md#pipes-and-output),
not an SDK stream API. K6 assumes weak fairness of the driver, including reply delivery.

- **K1. Omission inherits, an explicit subset replaces and widening fails.** Inv `Policy`. Mutation `spec:empty`.
- **K2. Only the current ticket wakes its waiter.** Inv `Correlated`. Mutation `spec:late`.
- **K3. A full pipe preserves unread bytes in order.** Inv `Fifo`. Mutation `spec:overwrite`.
- **K4. EOF follows delivery of every byte.** Inv `Drained`. Mutation `spec:eof`.
- **K5. Cancellation leaves no active descendant.** Inv `Stopped`. Mutation `spec:orphan`.
- **K6. The finite pipeline eventually stops.** Property `Settles`. Mutation `spec:wake`.
- **K7. A writer advances only by the acknowledged byte count.** Inv `Suffix`. Mutation `spec:short`.

## Alternatives

Treating an empty list as omission would restore every denied tool. Mutating a shared
registry per request would let concurrent callers change each other's grants. A view keeps
the selection local while the owner retains the bindings.

## Verification

The [host tests](../../../bindings/ts/src/Sandbox.test.ts) exercise scoped access, cancellation
and owner shutdown. The [SDK suite](../../../tests/sdk/parity.ts) checks cell transfer separately.
Neither a bounded model nor a proof of its arithmetic checks handler cooperation.

[Execution.tla](tla/Execution.tla) models two rights, two ticket generations, two participants,
two distinct bytes and one pipe slot. TLC reached 74 states at depth 10. The [witnesses](tla/check.tsv)
require a drain after reuse, a broken writer with a full pipe and a read before acknowledgment.

[Execution.lean](lean/Execution.lean) proves exact cumulative debit for every finite cost list
and natural budget. It also proves conservation of bytes across any sequence of valid short
writes. Both assume accurate counts. Neither proves preemption or memory accounting.

```sh
# Check law links, model verdicts and Lean mutations. This packet has no graph lab.
zig build spec trace -Dpackets=execution -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"
```

## References

- [Cell driver](../../../src/cell/cellrun.zig) and [JavaScript tool](../../javascript/000-overview/README.md)
- [Private volume](../002-volume/README.md) and [proposed handoff](../004-handoff/README.md)

### Prior art

[Wasmtime](https://github.com/bytecodealliance/wasmtime/blob/b3e41b606e082e98c8de485942a5543ed6800c8c/crates/wasmtime/src/runtime/store.rs#L1122-L1157)
separates the yield interval from total fuel. A pause should not grant more work.

### Research

[Late replies after cancellation and slot reuse](research/README.md)

[Specs](../../README.md)
