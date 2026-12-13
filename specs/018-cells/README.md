# 018. Cells

**A slice limits one run. The budget limits the whole cell, even across a restart.**

## Motivation

Take a cell with four steps of budget and a slice of two. Its module needs a fifth step.
The first stop leaves enough budget to continue. The second ends the cell.

```text
process A   run 2 steps --> paused (2 left) --> snapshot
                                                   |
process B   failed      <-- run 2 steps     <-- thaw (2 left)
```

If a thaw reset the budget to four, the module could take the fifth step. Law C2 rules that out.

## Design

- **Runs.** A run is one engine call: the cell's module, the prelude's `resolve` for a settled nested call, or the job queue. A module or resolve run that returns a value runs the jobs next on the fuel it left. The drained jobs leave the module pending, fulfilled, or rejected, and the cell waits, is done, or fails.
- **Slices.** With a slice, a run gets `min(slice, left)` fuel and the rest of the budget as overdraft. The engine stops a run between two instructions once its fuel is spent (`js.proceed`). A regular expression match cannot stop midway, so it spends the overdraft past the fuel. A sliced run therefore spends exactly what an unsliced run spends.
- **Pause or fail.** When a run exhausts its fuel, the cell pauses if budget remains. Otherwise it fails with `the cell ran past its step budget`.
- **Host calls.** A paused cell takes `proceed` and continues the stage it stopped in. A waiting cell takes `resolve`. The host may write a snapshot at any stop, and thaw it in another process after a crash. Every other call is refused and changes nothing.

## Invariants

- **C1. A run never holds more fuel than a slice, when the cell runs in slices.** Inv `FuelBounded`. Mutation `spec:fuel_past_slice`, `code:fuel_past_slice`. Test `sim:zjs`.
- **C2. The fuel the engine holds, its overdraft, and what it spent make the budget, across pauses, snapshots, and thaws.** Inv `BudgetConserved`. Mutation `spec:lose_overdraft`, `code:lose_overdraft`. Test `sim:zjs`.
- **C3. A paused cell has budget left, and a cell fails on its budget only when none is left.** Inv `PauseIffBudget`. Mutation `spec:pause_without_budget`, `code:pause_without_budget`. Test `sim:zjs`.
- **C4. A host call happens only at a stop that allows it: a settlement while waiting, a proceed while paused, and a snapshot at a stop. The cell refuses any other and changes nothing.** Inv `OnlyAtStops`. Mutation `spec:resolve_while_paused`, `code:resolve_while_paused`. Test `sim:zjs`.
- **C5. A paused cell continues the stage the engine stopped in, also after a thaw.** Inv `ResumesStage`. Mutation `spec:forget_stage`, `code:forget_stage`. Test `sim:zjs`.
- **C6. An ended cell stays ended.** Property `EndsAreFinal`. Mutation `spec:proceed_after_end`, `code:proceed_after_end`. Test `sim:zjs`.
- **C7. Every cell ends.** Property `CellEnds` under weak fairness of the host's calls and the engine's returns. Mutation `spec:slice_zero_starves`, `code:slice_zero_starves`. Test `sim:zjs`.

Three witnesses show the design configs are not vacuous: a thawed cell ends done (`WitnessThawThenDone`), a sliced cell fails on its budget (`WitnessBudgetFail`), and a thawed cell pauses in its jobs (`WitnessPausedJobs`). Spec mutation `thaw_loses_stage` shows that C5 also catches a thaw that forgets the stage.

## Alternatives

- **The overdraft, not a resumable match.** A match could save its backtrack stack and stop midway. That would put the regular expression scratch in every snapshot, and the overdraft keeps the budget exact without it.
- **Slices in the host, not in the engine.** The engine already stops between any two instructions. The cell picks the slice per run, so a host may widen it at any stop, as the sim does.

## Verification

### Model bounds

A cell is `idle`, `running`, or at a stop: `paused`, `waiting`, `done`, or `failed`. The engine spends one unit per step, from its fuel and then, for a match, from its overdraft. A run returns a value, throws, exits, or stops once its fuel is spent. `engineAt` is the stage the engine stopped in at a pause, which a snapshot keeps with the heap, so a thaw restores it.

`Snapshot` saves the cell at a paused or waiting stop, and `Thaw` restores the last snapshot after a crash, at most `MaxCrashes` times. The host settles at most `MaxResolves` calls, and the jobs leave the module waiting only on calls the host may still settle. Host calls and runs are fair, and crashes and spends are not.

`cellrun.cfg` has a budget of 4 in slices of 2, one call, and one crash. `cellrun-whole.cfg` has no slices, and `cellrun-tight.cfg` has slices of 1 with two calls and two crashes. `cellrun-lab.cfg` is the lab's walk, with a budget of 3 in slices of 1.

### The simulation compares sliced and uninterrupted runs

The [cell](../../src/cell/cell.zig) reports each engine call's outcome to `step` and carries out its plan. The simulation runs real cells under this protocol.

- **The engine keeps its own stop.** `js.proceed` continues the call or job run the engine stopped in, from `Vm.paused`, which the snapshot keeps. The core's stage tells the cell how to read the outcome: a module's value is its promise, and a resolve's `false` names an unknown call.
- **The simulation checks the composition.** The [shared runner](../../tests/sim/zjs.zig) runs each cell unsliced, then varies the slices and inserts snapshots, thaws and collections at seeded stops. Both runs must produce identical completions. The runner also tries invalid calls. `zig build sim -Dseed=0` replays one trace.

```sh
# Check the model and walk its state graph with the engine.
zig build spec lab -Dpackets=cellrun -Dtla2tools="$JAR" -Djava="$(command -v java)"

# Check the Lean models and replay the simulation.
zig build proofs -Dlean="$(command -v lean)"
zig build sim
```

## References

[Protocol](../../src/cell/cellrun.zig) · [TLA+ model](tla/Cellrun.tla) · [Fuel proof](lean/Fuel.lean) · [Simulation cases](dst/zjs_cell.mutations.json)

jxom approved laws C1 to C7 on 2026-12-08. A change to a law reopens its model, code and mutations.

[Specs](../README.md)
