# 009. Durable handoff

**A Brain journals each step, a Hand runs each operation once under its operation ID, and `fs.apply` lands a Hand's edits whole or not at all.**

The [takeover chapter](../007-takeover/README.md) fences owners of one stored head. This
chapter covers one Brain step that crosses the runtime boundary: a wait, a Hand's operation,
its reply and the edits it returns. The harness owns the journal. Zembed stays disposable.

## Motivation

A Brain can die at any point of a step. Before this chapter, a recovered cell named its calls
by local number only, so two owners could not tell one Hand effect from another. `fs.apply`
wrote file by file, so a kill midway left one new file beside one old one. A blind apply also
reverted a Brain edit made after the Hand's base.

## Design

### One step and its kill points

```text
 Brain                      journal              Hand (receipts by ID)
 wait on call ----------->  checkpoint, ID, base
   [kill: between checkpoint and journal commit]
   [kill: before dispatch]
 send ID, base ---------------------------------> run once, save receipt
   [kill: after send]
 reply -----------------> reply
   [kill: after reply]
 fs.apply(changes, base)
   [kill: after apply]
 resolve, next ---------> done ------> acknowledge
```

Recovery restores the journaled checkpoint with no replies. With a saved reply, it applies the
reply's edits against the base, then resolves the call. Without one, it sends the same
operation ID again, and the Hand answers a repeated ID from its receipt.

A stored Brain keeps an apply that returned `committed`, so its store's root has moved past
the checkpoint's. Each staged apply records the root it replaced and the apply's digest as the
overlay's last edit. A restore accepts a head one such apply past the checkpoint's root. The
restored run then steps only after `fs.apply` repeats that exact apply, which changes nothing.
Any other edit after the apply still refuses the checkpoint with `StaleSnapshot`.

### Operation IDs

Every tool and action call carries `operationId`: the run's `id`, each enclosing call number
from the root, then the call's number, joined by `/`. A checkpoint keeps the run's name, so a
restore, a replay under the same `id` and a takeover issue the same IDs.

A caller's `id` holds no `/`, so run `turn/2` cannot issue the IDs of run `turn`'s second call.
A replay with `answers` must name the recorded run's `id`, and fails with `Diverged` without
one. A raw snapshot keeps no name, so its restored calls carry an empty `operationId`, and the
Brain sends the ID it journaled.

| Call | Operation ID |
| --- | --- |
| The first call of run `turn-7` | `turn-7/1` |
| A call inside the run's second call, a `js.exec` | `turn-7/2/1` |
| An action's own first call, under call 3 | `turn-7/3/1` |

### The Hand's receipt

A Hand commits the operation ID and input before it starts a command, and the outcome after it
ends. A repeated ID then returns the saved outcome, and another input under that ID is refused.

```text
 Hand: claim ID -> run command -> save outcome -> reply
          [kill A]        [kill B]        [kill C]
 A, B: claim without outcome -> `uncertain`, never a second run
 C:    outcome saved         -> the same reply, no second run
```

Kills A and B leave the same record, so no protocol between Brain and Hand can tell them apart.
D1 therefore holds as at most once. Only the command's own effects settle it, or an effect that
commits in one transaction with the receipt. The harness owns both, since Zembed runs no
process. [`brain-crash.ts`](../../../tests/sdk/brain-crash.ts) kills a real command at each point.

### Apply

`fs.apply(mount, changes, { base })` compares the Hand's result, its base and the current files
path by path. A path the Hand left as the base showed keeps the newer Brain edit. A path both
sides changed differently returns `conflict` and changes nothing. A store commits every change
in one head swap.

An entry the Hand made again under its own deletion, as `rm -r d; mkdir d` leaves, is opaque. It
differs from a plain entry, and the apply removes and hides the old path before it makes the
new one, so the backend's entries below it stay deleted.

### Scripts on a store

A shell or Python script writes the private tree directly, one file operation at a time. A
commit per operation would rewrite the catalog each time, so a script that writes n files
would store O(n²) bytes. The owner instead publishes every edit since the last head in one
swap at each point where the script's work leaves the runtime:

```text
 script: printf 120 >> n; hand build; ...
   edit n (tree only, revision 7, head at 6)
   [kill: nothing committed, n unchanged]
   wait on `hand build` -> one swap, head at 7 -> call reaches the Brain
   [kill: n holds 120, the Brain journals the call]
```

The boundaries are a script's result, its wait on a call, a checkpoint, and any `fs` call,
including a read, since each one shows the script's edits outside. A run between slices
commits nothing, so a kill there loses every edit since the last boundary and the Brain runs
the step again from its journal. A fenced owner's swap fails with `OwnershipLost` before the
result or call leaves, so it neither commits nor issues a call.

A checkpoint binds the committed root, and its journaled replies never repeat a write. A
restore in a new owner therefore resumes a shell or Python wait over the stored files. A
Brain killed before it journals a step runs that step again over the files the store kept.

### Blocked synchronous calls

A synchronous call whose answer comes later, such as `readFileSync` on a backend still loading
the path or a `sync` tool action no handler supplies, stops the cell with a pending call. The
call carries an operation ID as an asynchronous call does, so the Brain journals it before
dispatch:

```text
 guest: fs.appendFileSync(log, 'w'); fs.readFileSync(a)
   append lands in the tree
   read: backend Pending -> cell stops, pending `fs.load` (turn-1/1)
   [kill: checkpoint resumes inside readFileSync, append not repeated]
   host answers turn-1/1 -> the read runs again and returns the loaded text
```

The answer reaches the paused call itself, and a tool's answer replaces its action, so a
resumed call never reaches its Hand or backend twice. An answer to another call that arrives
first waits outside the heap until the blocked call returns, and a checkpoint refuses with
`Busy` until then.

### Backend changes

A writable backend applies a change outside the runtime, so a kill between its send and its
reply leaves the Brain unsure whether it landed. A restored wait sends the change again. Each
change therefore carries the operation ID of the guest call that makes it:

| Change made by | Operation ID |
| --- | --- |
| A guest's `tools.fs` call, the run's second call | `turn-7/2` |
| The third Node file change of run `turn-7` | `turn-7#3` |
| The first Node file change of a child under call 2 | `turn-7/2#1` |
| A host's own `runtime.fs` call | empty |

A Node file call is synchronous and takes no call number, so the guest's `fs` module counts
the cell's changes in the heap. A checkpoint keeps the count, and a blocked call runs again
with its saved input, so a restore and a takeover repeat each change's ID:

```text
 guest: fs.writeFileSync('/w/notes', 'a')     change turn-w#1
   backend applies it, keeps receipt (turn-w#1, /notes)
   [kill: after send, before reply -> cell waits on fs.load]
 restore, fs.load settles -> the write runs again as turn-w#1
   backend finds the receipt, applies nothing
```

One guest call changes each path at most once, as `rm -r` removes each entry once. A backend
that keys a receipt on the ID and the path therefore applies each change once. An empty ID
marks a change outside a journaled call, which no receipt covers.

## Laws and invariants

D1 to D4 constrain one Brain step under kills at each boundary. They assume a journal and a
Hand receipt table that survive a kill, and they make no progress guarantee.

- **D1. A Hand runs each operation, and a backend applies each change, at most once across kills and takeovers.** Inv `Once`. Mutation `spec:rekey`, `code:fresh_run_id`, `code:raw_named`, `code:slash_run_id`, `code:answers_unnamed`, `code:script_reclaimed`, `code:resume_redispatch`, `code:operation_dropped`. Test `sim:durability`, `schedule:durability`.
- **D2. A reported step is durable with its files, and its checkpoint resumes over them.** Inv `Durable`. Mutation `spec:early`, `code:apply_unpublished`, `code:landed_refused`, `code:landed_any`, `code:script_unpublished`, `code:exec_unpublished`, `code:early_ack`, `code:blocked_unsaved`, `code:pending_eagain`. Test `sim:durability`, `schedule:durability`, `blood:sdk/store_tests#a store that refuses a head leaves the whole commit or nothing`, `blood:js/cellular_tests#a blocked call waits in its slot and resumes with the answer`.
- **D3. A kill during an apply or a script leaves the old files or the new files.** Inv `Whole`. Mutation `spec:split`, `code:apply_per_edit`, `code:script_sliced`. Test `sim:durability`, `schedule:durability`, `blood:sdk/store_tests#a store that refuses a head leaves the whole commit or nothing`.
- **D4. An apply keeps a Brain edit made after the Hand's base, and every Hand edit.** Inv `Kept`. Mutation `spec:blind`, `code:merge_blind`, `code:merge_opaque`. Test `sim:durability`, `schedule:durability`.

## Alternatives

A hash of the call's input as its ID lost, since two identical calls in one run must differ. A
counter per process lost, since a takeover restarts it.

Applying file by file with a rollback log lost to one staged copy and one head swap. The swap
costs one copy of the overlay's upper volume and needs no recovery step.

A commit per script operation lost to one swap per boundary. Per operation, a kill would keep
a prefix of the script that the Brain then runs again, so an append would land twice. Refusing
a store for scripts lost because Nanocode and Zeptos run shell, Python and JavaScript over one
durable tree. Each swap encodes the whole private tree, as a JavaScript `rm` already does.

## Verification

[Durability.tla](tla/Durability.tla) models one step with kills at every boundary, a Brain
edit after the base, a split apply and an early report.

| Config | Bounds | Result |
| --- | --- | --- |
| `durability` | 2 kills | model-checked, 50 distinct states |
| `durability-deep` | 5 kills | model-checked, 104 distinct states |

Four faults violate their laws, and two witnesses reach a resend after a kill and a kept edit
after a kill.

[`tests/sim/durability.zig`](../../../tests/sim/durability.zig) drives the Zig SDK through
all 128 schedules. JavaScript, shell and Python cells wait on two Hand calls, with their files
in memory or in a store, and each appends to the private tree before its first wait. A fourth
Brain makes both Hand calls and its file calls synchronously, so each wait is a blocked call.
Each cell is killed at one of six boundaries in either step, or not at all. Sixteen more schedules kill
a stored apply after it returns or during its commit, restore a raw snapshot, resume a nested
child's call beside an action's calls, and replay answers with and without the run's `id`.
For shell and Python they also kill a script's commit at its wait, kill an `exec` between
slices and rerun it, and run a fenced owner's script. Two block a synchronous Node read on a
backend load and kill the Brain at that wait, and hold an answer behind a blocked call. The model checks one step without a
store, so the resume over a landed apply and the script commits rest on the simulation alone. Each code mutation fails the
simulation, which `zig build mutants -Dpackets=durability` requires.

```sh
# Model-check the packet, check traceability and run the simulation.
zig build spec trace -Dpackets=durability -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim-durability
zig build mutants -Dpackets=durability
```

## References

- [Takeover and receipts](../007-takeover/README.md) and [handoff](../004-handoff/README.md)
- Zeptos's operation IDs, `context.operationId`
