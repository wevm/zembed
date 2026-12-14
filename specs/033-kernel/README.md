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
Os.create(options) -> owner  -> close, private fork/apply, stored id/suspend/getJob
                       | scope(options)
                       v
                      view   -> scope, capabilities, fs, exec, spawn, installed programs and tools
                       | spawn({ command, args })
                       v
                      job    -> id, stdin, wait, cancel
```

An owner includes the view operations. Each scope produces a distinct object without owner
methods. A job handle controls only that job. Closing an owner stops its jobs, releases its
resources and invalidates its views. Repeated close has no effect.

`Os.create()` starts in an empty private `/work`. `files` seeds only that tree at creation.
`tools: [files()]` adds [text operations](../034-volume/README.md) without a VM. Each job tree
has fresh scratch space at `/tmp`. Neither directory needs a host filesystem.

### Stores and mounts

Choose [machine storage](../037-store/README.md) and [external volumes](../034-volume/README.md)
independently. `store` keeps execution and private files across owners. `mounts` adds live
filesystems to the namespace. Each provider owns its files with or without a store.

| Options | Private `/work` and execution | External files |
| --- | --- | --- |
| Neither | In memory only | None |
| `store` | Save to the machine head | None |
| `mounts` | In memory only | Use each live provider |
| Both | Save to the machine head | [Rebind](../036-handoff/README.md#mounts-on-restore) each provider without rollback |

`Os.create` always starts fresh. Only `Os.restore` resumes a machine. Set `id` only with a
store. Omit it to select `default`.

`cwd` defaults to `/work`. Nanocode chooses `/w` for its worker. That path has no special
meaning to the kernel.

```ts
// Proposed API. The host supplies a machine store and a live workspace adapter.
import { Os } from 'zembed'
import { files } from 'zembed/tools'

function createMachine(store: Os.Store, workspace: Os.Volume) {
  return Os.create({
    store,
    mounts: { '/w': workspace },
    cwd: '/w',
    permissions: { read: ['/w', '/work'], write: ['/work'] },
    tools: [files()],
  })
}
```

### Authority

Registration grants access. The harness installs programs and supplies each interpreter's
guest tools once. A host callback runs with the host's authority and must enforce its own
policy. A host API such as `os.files` does not install a guest callback.

```ts
// Give JavaScript one lookup, then remove it from a view.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({ programs: [javascript({ tools: { price: () => 21 } })] })
try {
  const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
  console.log(result.output) // [{ type: 'text', text: '42' }]
  const view = os.scope({ programs: ['js'], tools: [] })
  await view.js.exec({ source: 'text(6 * 7)' })
} finally {
  await os.close()
}
```

On a scope or run, `programs` and `tools` select names from the parent. Omit either list to
inherit it. Pass `[]` to disable only that category. Reject widening, duplicate names and
handler substitution. Check every call in a batch before dispatching the first one.

Reserve `permissions` for `read`, `write`, `env`, `clock`, `random` and `net`. Without mounts,
default to private files only. With mounts, require explicit permissions even for private files.
Never import the host's environment, credentials or filesystem implicitly.

Omitting `permissions` inherits the parent's resource access. An explicit object replaces it.
Missing fields grant nothing. Reject widening. `permissions: {}` denies all resource access
through the kernel. It does not remove programs or callbacks.

Check resolved resources at use, including child commands, inherited handles and each HTTP hop.
The host supplies credentials outside the guest. Recheck authority after waits before new work.
Apply [sandbox restore rules](../032-sandbox/README.md) to saved authority. A view cannot swap providers.

`capabilities` reports effective direct commands, shell commands, languages, host tools, mounts
and network access. An absent command may lack permission. Only the host can distinguish a
missing pack from a denial and approve a different route for the whole script.

Nanocode's automatic router checks the whole script before dispatch. Never execute a local
prefix, fall back after dispatch or reroute a denial. Check dynamic command names at use.

### Program admission

`os.exec({ command: 'cat', args: ['names.txt'] })` passes arguments literally. `os.spawn` takes
the same command and returns a job. Only a shell parses shell syntax. Reject duplicate
registrations, empty command names and missing top-level programs before effects.

Each installed interpreter exposes its own namespace. Pass source to `os.js.exec`,
`os.psh.exec` or `os.python.exec`. Check the same program identity for source and command
aliases. Registration determines which methods exist. A scope can restrict their use.

Freeze one registry per owner. Bind each command and language to a program and its image identity.
Resolve names against that registry, never the host's `PATH`. Check each utility against
`programs` even inside a shell. A shell builtin still needs permission for each effect.

| Optional registration | Entry points | Boundary |
| --- | --- | --- |
| `javascript()` | `os.js`, `js -e <source>`, optional `ts` | Each cell uses the caller's files, budget and named guest tools. |
| `psh()` | `psh`, `cat`, `sort` and other declared utilities | Use the kernel's files, pipes and child requests. Builtins need not be direct commands. |
| `python()` | `python3`, source `python` | Load RustPython and its data separately. Advertise supported modules. |
| `command()` | Host name | A trusted handler receives scoped streams, files, arguments and a stop signal. |

No pack promises GNU Bash, GNU utilities, CPython or native extension compatibility.
Keep the interpreter and its libraries outside the kernel. A host command runs with the host's
own authority. The scoped arguments cannot confine arbitrary host code.

Check four independent properties of each adapter on the selected target and mounts. Require
bounded execution for every program. Check the other properties when a request needs them.
Refuse an unsupported execution mode before that program can cause effects.

| Requirement | Evidence the driver needs |
| --- | --- |
| Bounded execution | A bound on work before control returns, including native primitives, or an isolated executor the host can stop. |
| Deferred I/O | Resume at the exact call after a wait. Never restart source on a cache miss. |
| Streaming | Support incremental reads and writes. An adapter that needs all input up front accepts only finite input within its cap. |
| [Handoff](../036-handoff/README.md) | Save and restore all live state at the requested boundary. A local wake alone cannot do this. |

An adapter without handoff support may run in memory. A persistent owner needs
[automatic checkpoints](../036-handoff/README.md#automatic-checkpoints) even without `suspend()`.
Reject a nonportable program before it starts, including a child that a shell launches later.
A synchronous file API needs immediate answers or a way to park that preserves the call stack.
Never block the Wasm driver on its own event loop.

### JavaScript sessions

`os.js.exec({ source })` starts fresh. `os.js.session.create()` keeps one JavaScript realm
across [sequential turns](../018-cells/README.md#session-turns). Both paths share the machine's
files. Other programs share neither the realm nor its globals.

```ts
// Proposed API. Restore a JavaScript binding without rewinding the workspace.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({ programs: [javascript()] })
try {
  const session = os.js.session.create()
  await session.exec({ source: 'globalThis.count = 40' })
  const snapshot = session.snapshot()
  session.close()

  const resumed = os.js.session.restore({ snapshot })
  const result = await resumed.exec({ source: 'text(globalThis.count + 2)' })
  console.log(result.output) // [{ type: 'text', text: '42' }]
  resumed.close()
} finally {
  await os.close()
}
```

`os.js.spawn` and `session.spawn` return a manual cell. The caller inspects `state`, calls
`proceed` on a pause and settles a pending call with `resolve` or `reject`. `os.js.restore`
resumes an independent cell. Use `os.js.session.restore` for a session snapshot.

Snapshot a session while idle, paused or waiting. Restore exposes an unfinished turn through
`session.current` without dispatch. Reject another turn with `busy` until the current one ends.
Closing the session invalidates its turn. Closing the owner invalidates every session.

A snapshot grants no authority. Match program and tool identities before resuming. Intersect
each saved list with the current scope and apply the tighter limits. Never replace providers
or repeat an effect on restore. Only [machine recovery][recovery]
can restore a job's files, pipes, charges and delivery order together.

[recovery]: ../036-handoff/README.md#recovery-order

### The driver owns the run loop

The pure Zig kernel accepts one event and returns a plan. Only the driver performs I/O.
It queues immediate and deferred completions outside the step. A completion names the owner
epoch, job, process slot, generation and request. Reject stale or duplicate tickets without a wake.

Consume the matching ticket before queuing the waiter. Save the result until the adapter accepts
it. A restored wait needs a local producer, an ordered completion or an explicit stop.
Never wait for a callback that died with the driver. [Handoff](../036-handoff/README.md#recovery-order)
defines which evidence permits continuation.

The driver polls the first ready adapter with a work allowance and an optional completion.
Charge the work it reports before the next poll. A slice limits one poll. The job budget
limits the whole tree. Pin each pack's cost units to its image.

Fuel does not measure elapsed time. An isolated executor can enforce a deadline without
cooperation from a guest. It still needs a meter for any fuel limit it accepts.

| Poll result | Kernel action |
| --- | --- |
| Yield | Put the process at the tail of the ready queue once. |
| Wait | Register the request, pipe or child and check readiness in one step. A matching wake queues the process once. |
| Exit or fault | Close inherited endpoints, settle children and notify the parent. Never poll the process again. |

An adapter may schedule internal tasks within its allowance. It must charge them to the same
job and register child programs with the kernel. A child request queues work rather than
calling the driver recursively. No background task may outlive the job.

### Pipes and output

Bound each pipe in bytes. A full pipe parks writers. The last reader's close wakes writers
with `EPIPE`. The last writer's close permits EOF only after buffered bytes drain. Cancelling
a job stops descendants and wakes blocked calls.

A nonempty write can accept a prefix. Reserve its bytes and completion together. The reader
may consume those bytes before the writer receives the count. Keep the request outstanding
until delivery. Advance by the acknowledged count once and offer only the remaining suffix.

An empty request completes immediately. A wait consumes no bytes. Reject a successful zero
count for a nonempty write or a count larger than the offer. A yield retains no guest pointer.

`os.exec` means `os.spawn` followed by `wait`. Input defaults to EOF. Only jobs accept a pipe.
`stdin.end()` sends EOF. Drain both output streams even without a listener. Sequence byte and
guest output events per job. Streamed events do not certify publication.

For durable jobs, accept only initial input until a caller can recover the accepted stdin
offset and EOF after a lost acknowledgment. Reject unsupported pipe input before admission.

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

K1 applies separately to each name list and to resource permissions. K2 through K5 and K7
constrain reachable states. K6 requires progress only for the finite pipeline under weak
fairness of the driver, including delivery of the pending reply.

- **K1. Omission inherits, an explicit subset replaces and widening fails.** Inv `Policy`. Mutation `spec:empty`.
- **K2. Only the current ticket wakes its waiter.** Inv `Correlated`. Mutation `spec:late`.
- **K3. A full pipe preserves unread bytes in order.** Inv `Fifo`. Mutation `spec:overwrite`.
- **K4. EOF follows delivery of every byte.** Inv `Drained`. Mutation `spec:eof`.
- **K5. Cancellation leaves no active descendant.** Inv `Stopped`. Mutation `spec:orphan`.
- **K6. The finite pipeline eventually stops.** Property `Settles`. Mutation `spec:wake`.
- **K7. A writer advances only by the acknowledged byte count.** Inv `Suffix`. Mutation `spec:short`.

## Alternatives

[Linux Kernel Library][lkl] delegates threads and synchronization to the host. Zembed keeps
the host boundary but drops the thread requirement. [AgentOS][registry] maps command names
to drivers. Zembed rejects conflicting names rather than let registration order choose authority.

[Tock][tock] validates process identity after indexing a slot. [seL4][sel4] removes the reply
binding before it wakes the receiver. [CapROS][capros] records a restart error when a volatile
service holds the reply and [checks the call count][restart] before waking the process.

[Wasmtime][fuel] separates the yield interval from total fuel. [psh][psh-step] counts
safepoints and [runs its own tasks][psh-sched]. Map `Yield` and `Blocked` separately, as
[Nanocode does][poll]. One shell safepoint does not bound a whole utility.

[RustPython's `enter`][python] runs a closure. [Nanocode's limiter][limit] meters bytecode,
iterators and regex work but leaves some native operations unbounded. Its [shell adapter][adapter]
also buffers stdin and can retry against a larger copy of a deferred tree. Neither behavior
qualifies as a streaming, resumable call.

[gVisor][pipe] preserves atomicity for small pipe writes. Zembed follows [Nanocode][stream]
instead. A one-byte pipe can accept a longer write in parts. The adapter must
[finish the suffix][write-all].

## Verification

[Kernel.tla](tla/Kernel.tla) checks two rights, two ticket generations, two processes,
two distinct bytes and one pipe slot. TLC reached 74 states at depth 10. Witnesses require
a drain after reuse, a broken writer with a full pipe and a read before acknowledgment.

[Kernel.lean](lean/Kernel.lean) proves exact cumulative debit for every finite cost list
and natural budget. It also proves conservation of bytes across any sequence of valid short
writes. Both assume accurate counts. Neither proves adapter preemption or memory accounting.

```sh
# Check all five proposals, then the Lean proofs and their planted faults.
zig build spec trace -Dpackets=kernel,volume,files,handoff,store -Dtla2tools="$TLA2TOOLS_JAR"
zig build proofs -Dlean="$LEAN"
```

These are model-only packets. `trace --model` checks the law links. Each implementation must
add a graph lab, code mutations and deterministic simulations through the real host before release.
Require public end-to-end tests in all three SDKs on native and Wasm. No model replaces them.

| Mandatory host case | Observable result |
| --- | --- |
| Create with neither option, each alone and both | Only `store` enables recovery. Only `mounts` adds external paths. `id` alone fails. |
| Mount `/w` with read rights only and seed `/work` | Relative paths start in `/work` unless `cwd` overrides it. Neither route grants a write. |
| Scope with `{}`, `permissions: {}` and a wider child | Only the first reads. The wider scope fails. No owner method leaks. |
| Register `price`, then run with `tools: []` | Only the first run can call `price`. Both can run JS. The next unscoped run keeps `price`. |
| Scope with `programs: []` or send a batch with one unknown tool | No interpreter starts in the first case. No callback runs in the second. |
| Reuse a waiter, then deliver its old reply | No wake. Only the new reply completes the job. |
| Run the [README example](../../README.md#usage) | After exit zero, `files.read` returns `Ada\nZoe\n` from the shell's output file. |
| Allow `psh` but deny `sort` | Neither direct execution nor the shell utility runs `sort`. No host fallback. |
| Give piped stdin to a Python adapter that needs all input up front | Refuse before reading stdin. A finite byte input within the cap works. |
| Run a synchronous-only adapter on a deferred mount | Refuse before executing source. Never rerun it to fetch a missing path. |
| Offer `AB` to a one-byte pipe, drain `A` before the writer wakes | The next offer is `B`. The reader receives `AB` exactly once. |
| Fill a pipe, then drain, close or cancel | Exact bytes before EOF, `EPIPE` or one cancellation receipt. No orphan. |
| Send `ff 00 41`, emit `note` on stderr, exit 7 | Preserve both streams, the code and the private file. |
| Spend the final fuel unit in a child, then resume | Refuse the next charge. A smaller output cap alone only truncates capture. |
| Edit `19` to `21`, then read from JS, `cat` and Python | JS and `cat` read `21`. Python doubles it to `42`. |

Check the [standalone budget](../../bench/budgets.zon) independently. A file-only build must
load no interpreter. Report separate native and Wasm sizes for the kernel and each pack,
including [Python data][data]. Check the imports as well as the file size.

## References

- [Cell driver](../../src/cell/cellrun.zig) and [SDK parity](../../tests/sdk/parity.ts)
- [Private publication](../036-handoff/README.md) and [file identity](../035-files/README.md)
- [Nanocode routing](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/hands/src/auto.rs#L93-L150)
- [Nanocode shell registry](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/shell.rs#L24-L59) and [psh host operations](https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/host.rs#L397-L441)

[lkl]: https://github.com/lkl/linux/blob/642b93a78e92460fa95bb9fab0c9ed9565f3173d/arch/lkl/kernel/setup.c#L79-L110
[tock]: https://github.com/tock/tock/blob/3a7569fc41fe5ddb8138692faa035a1f46de517c/kernel/src/kernel.rs#L100-L113
[sel4]: https://github.com/seL4/seL4/blob/6afa59fbcddffdb7029ab5559c10a0cad5caaa74/src/kernel/thread.c#L130-L166
[capros]: https://github.com/capros-os/capros/blob/39a3b3e9bbd6723042e47f95193ec964346a385c/src/sys/kernel/kern_Ckpt.c#L634-L649
[restart]: https://github.com/capros-os/capros/blob/39a3b3e9bbd6723042e47f95193ec964346a385c/src/sys/kernel/kern_Activity.c#L937-L945
[registry]: https://github.com/rivet-dev/agentos/blob/181205c73e9a8bd6bc6a5fc0657579861578d3b4/crates/vm-kernel/src/command_registry.rs#L46-L83
[fuel]: https://github.com/bytecodealliance/wasmtime/blob/b3e41b606e082e98c8de485942a5543ed6800c8c/crates/wasmtime/src/runtime/store.rs#L1122-L1157
[psh-step]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/lib.rs#L366-L432
[psh-sched]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/sched.rs#L303-L365
[poll]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/shell.rs#L406-L421
[python]: https://github.com/RustPython/RustPython/blob/b2626c56dedfbd7d6f516e53f2fc392a514a0b31/crates/vm/src/vm/interpreter.rs#L586-L632
[limit]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/patches/rustpython-vm/src/vm/limit.rs#L1-L29
[adapter]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/shell.rs#L168-L260
[pipe]: https://github.com/gvisor/gvisor/blob/fd71ae9235f9c2e1aaf24aa2e1ab2f4076fc32b9/pkg/sentry/kernel/pipe/pipe.go#L272-L292
[stream]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/file.rs#L544-L592
[write-all]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/command.rs#L417-L426
[data]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python-data/src/lib.rs#L9-L31

[Specs](../README.md)
