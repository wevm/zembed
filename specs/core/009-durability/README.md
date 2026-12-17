# 009. Durable handoff

**A Brain journals each step, a Hand runs each operation once under its operation ID, and `fs.apply` lands a Hand's edits whole or not at all.**

The [takeover chapter](../007-takeover/README.md) fences owners of one stored head. This
chapter covers one Brain step that crosses the sandbox boundary: a wait, a Hand's operation,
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

### Operation IDs

Every tool and action call carries `operationId`: the run's `id`, each enclosing call number
from the root, then the call's number, joined by `/`. A checkpoint keeps the run's name, so a
restore, a replay under the same `id` and a takeover issue the same IDs.

| Call | Operation ID |
| --- | --- |
| The first call of run `turn-7` | `turn-7/1` |
| A call inside the run's second call, a `js.exec` | `turn-7/2/1` |
| An action's own first call, under call 3 | `turn-7/3/1` |

### Apply

`fs.apply(mount, changes, { base })` compares the Hand's result, its base and the current files
path by path. A path the Hand left as the base showed keeps the newer Brain edit. A path both
sides changed differently returns `conflict` and changes nothing. A store commits every change
in one head swap.

## Laws and invariants

D1 to D4 constrain one Brain step under kills at each boundary. They assume a journal and a
Hand receipt table that survive a kill, and they make no progress guarantee.

- **D1. A Hand runs each operation at most once across kills and takeovers.** Inv `Once`. Mutation `spec:rekey`, `code:fresh_run_id`. Test `sim:durability`.
- **D2. A reported step is durable with its files.** Inv `Durable`. Mutation `spec:early`, `code:apply_unpublished`. Test `sim:durability`.
- **D3. A kill during an apply leaves the old files or the new files.** Inv `Whole`. Mutation `spec:split`, `code:apply_per_edit`. Test `sim:durability`.
- **D4. An apply keeps a Brain edit made after the Hand's base.** Inv `Kept`. Mutation `spec:blind`, `code:merge_blind`. Test `sim:durability`.

## Alternatives

A hash of the call's input as its ID lost, since two identical calls in one run must differ. A
counter per process lost, since a takeover restarts it.

Applying file by file with a rollback log lost to one staged copy and one head swap. The swap
costs one copy of the overlay's upper volume and needs no recovery step.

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
all 20 schedules: JavaScript, shell and Python cells, each killed at one of five boundaries or
not at all, and a stored apply killed after it returns or during its store commit. Each code
mutation fails the simulation, which `zig build mutants -Dpackets=durability` requires.

```sh
# Model-check the packet, check traceability and run the simulation.
zig build spec trace -Dpackets=durability -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim-durability
zig build mutants -Dpackets=durability
```

## References

- [Takeover and receipts](../007-takeover/README.md) and [handoff](../004-handoff/README.md)
- Zeptos's operation IDs, `context.operationId`
