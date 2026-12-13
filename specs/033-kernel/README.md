# 033. Kernel and jobs

**The proposed `Os` runs a tree of programs under one host, one permission ceiling and one budget.**

## Motivation

An agent must share files across programs without sharing ambient host access. A host may need
only file tools. An independent [cell](../018-cells/README.md) must still run without a kernel.
Neither a slow volume nor a full pipe may block the thread that can release it.

## Design

### Ownership and admission

This chapter specifies a new API beside `Runtime`. It does not change how a standalone cell runs.
Use the same semantics in Zig, Rust and TypeScript. Keep native pointers and provider callbacks
out of portable state.

```text
Host handles and the authority each retains:
Os.create(options) -> owner  -> close, private fork/apply, durable suspend/job
                       | scope(options)
                       v
                      view   -> scope, capabilities, fs, optional files, exec, spawn
                       | spawn(command)
                       v
                      job    -> id, stdin, wait, cancel
```

An owner includes the view operations. Each scope produces a distinct object without owner
methods. A job handle controls only that job. Closing an owner stops its jobs, releases its
resources and invalidates its views. Repeated close has no effect.

`Os.create()` starts in an empty private `/work`. `files` seeds that tree. `tools: [files()]`
adds [text operations](../034-volume/README.md) without a VM. An attached owner instead supplies
`mounts`, `cwd` and explicit `permissions`. Never combine live mounts with private seeds or persistence.

Private defaults allow local files and installed embedded programs. Each job tree has fresh
scratch space at `/tmp`. Neither mode imports host paths, commands, credentials, environment,
guest clock samples, entropy, tools or network access. Installation alone grants no host effect.

`permissions` names `read`, `write`, `run`, `env`, `tools`, `clock`, `random` and `net`.
Omission at a scope or command inherits the parent. An explicit object replaces it.
Missing fields grant nothing. Reject the whole request on any widening. `{}` allows nothing.

Check resolved resources at use, including child commands, inherited handles and each HTTP hop.
The host supplies credentials outside the guest. Recheck authority after waits before new work.
Apply [sandbox restore rules](../032-sandbox/README.md) to saved authority. A view cannot swap providers.

`capabilities` reports effective direct commands, shell commands, languages, host tools, mounts
and network access. Inspect it before routing. A missing program may justify separate approval
for a whole script. Never execute a prefix, fall back after dispatch or reroute a denial.

### Programs and scheduling

Accept exactly one of literal `argv` and `language` with `source`. Reject duplicate registrations,
empty command names and missing top-level programs before effects. Source and direct execution
require the same program permission. Only a shell parses shell syntax.

| Optional registration | Entry points | Boundary |
| --- | --- | --- |
| `javascript()` | `js`, optional `ts` | A fresh cell uses the job's files, budget and named guest tools. |
| `psh()` | `psh`, declared utilities | Publish the supported subset. Builtins need not be executable names. |
| `python()` | `python3`, source `python` | Load RustPython and its data separately. Advertise supported modules. |
| `command()` | Host name | A trusted handler receives scoped streams, files, arguments and a stop signal. |

No pack promises GNU Bash, GNU utilities, CPython or native extension compatibility.
Reject synchronous file APIs on deferred mounts unless the adapter can suspend safely.
An adapter must yield within an enforceable bound or reject that execution mode before admission.

The pure Zig kernel accepts one event and returns a plan. Only the driver performs I/O.
It queues immediate and deferred completions outside the step. A completion names the owner
epoch, job, process slot, generation and request. Reject stale or duplicate tickets without a wake.

Rotate runnable processes in FIFO order. A slice yields, parks on a request, pipe or child,
exits or faults. A parked process leaves the queue until one wake. Register the waiter and
check readiness in one step. A yield retains no guest pointer.

Bound each pipe in bytes. A full pipe parks writers. The last reader's close wakes writers
with `EPIPE`. The last writer's close permits EOF only after buffered bytes drain. Close
all inherited endpoints on exit. Cancelling a job stops descendants and wakes blocked calls.

`exec` means `spawn` followed by `wait`. Input defaults to EOF. Only `spawn` accepts a pipe.
`stdin.end()` sends EOF. Drain both output streams even without a listener. Sequence byte and
guest output events per job. Streamed events do not certify publication.

### Limits and results

Reserve process slots, descriptors, queue entries and memory before admission or growth.
Charge fuel, operations and transferred bytes across descendants. Bound elapsed time with a
host deadline. Each scope may tighten limits. A slice, wait or restore grants no fresh allowance.

An omitted limit uses a finite host ceiling. Reject an unbounded configuration.
Refuse excess work before mutation. Cap retained output separately, mark `truncated` and keep
draining against the I/O budget. Record usage and peak memory. Select release defaults by measurement.

`Os.HostError` reports admission or driver errors, including `busy`, `denied`, `unsupported`,
`limit`, `closed` and `ownership-lost`. An error never implies safe retry. After admission,
`wait` and `cancel` converge on one owned receipt unless ownership transfers.

| Status | Evidence and disposition |
| --- | --- |
| `exited` | Only this case carries an exit code. Publish private changes even for nonzero exit. |
| `signaled`, `failed`, `limited`, `timed-out`, `cancelled` | Stop the tree and drop staging. Keep confirmed live writes. |
| `interrupted` | No compatible continuation survives. Do not restart the command. |
| `uncertain` | List unresolved effect IDs. This takes precedence over cancellation and interruption. |

Retain stdout and stderr as bytes, decode text on request and keep JS text and image output.
Report missing commands separately from exit 127. A job's change summary confers no right to apply it.

## Laws and invariants

K1 defines permission resolution. K2 through K5 constrain reachable states. K6 requires progress
only for the finite pipeline under weak fairness of the driver, including delivery of the pending reply.

- **K1. Omission inherits, an explicit subset replaces and widening fails.** Inv `Policy`. Mutation `spec:empty`.
- **K2. Only the current ticket wakes its waiter.** Inv `Correlated`. Mutation `spec:late`.
- **K3. A full pipe preserves unread bytes in order.** Inv `Fifo`. Mutation `spec:overwrite`.
- **K4. EOF follows delivery of every byte.** Inv `Drained`. Mutation `spec:eof`.
- **K5. Cancellation leaves no active descendant.** Inv `Stopped`. Mutation `spec:orphan`.
- **K6. The finite pipeline eventually stops.** Property `Settles`. Mutation `spec:wake`.

## Alternatives

A VM per tool duplicates policy and increases the file-only download. A host shell changes
the permission and recovery boundary. A synchronous wait on the Wasm driver can deadlock.

## Verification

[Kernel.tla](tla/Kernel.tla) checks two rights, two ticket generations, two processes,
two distinct bytes and one pipe slot. TLC reached 46 states at depth 8. The witnesses
require a drain after reuse and a broken writer with a full pipe.

[Kernel.lean](lean/Kernel.lean) proves exact cumulative debit for every finite cost list
and natural budget. It assumes the driver charges every cost once. It does not prove adapter
preemption or memory accounting.

```sh
# Check all four proposals, then the Lean proofs and their planted faults.
zig build spec trace -Dpackets=kernel,volume,files,handoff -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"
```

These are model-only packets. `trace --model` checks the law links. Each implementation must
add a graph lab, code mutations and deterministic simulations through the real host before release.
Require public end-to-end tests in all three SDKs on native and Wasm. No model replaces them.

| Mandatory host case | Observable result |
| --- | --- |
| Scope with inherited rights, `{}` and a wider child | Only the first reads. The wider scope fails. No owner method leaks. |
| Reuse a waiter, then deliver its old reply | No wake. Only the new reply completes the job. |
| Fill a pipe, then drain, close or cancel | Exact bytes before EOF, `EPIPE` or one cancellation receipt. No orphan. |
| Send `ff 00 41`, emit `note` on stderr, exit 7 | Preserve both streams, the code and the private file. |
| Spend the final fuel unit in a child, then resume | Refuse the next charge. A smaller output cap alone only truncates capture. |
| Edit `19` to `21`, then read from JS, `cat` and Python | JS and `cat` read `21`. Python doubles it to `42`. |

Check the [standalone budget](../../bench/budgets.zon) independently. A file-only build must
load no interpreter. Report separate native and Wasm sizes for the kernel and each pack.

## References

- [Cell driver](../../src/cell/cellrun.zig) and [SDK parity](../../tests/sdk/parity.ts)
- [Private publication](../036-handoff/README.md) and [file identity](../035-files/README.md)
- [Nanocode routing](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/hands/src/auto.rs#L93-L150)
- [Shell registry](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/shell.rs#L24-L59) and [Python adapter](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/shell.rs#L121-L260)

[Specs](../README.md)
