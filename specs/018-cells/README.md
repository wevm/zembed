# 018. Cells

The run protocol of a Code Mode cell on the zembed engine: how a run gets its fuel, when a run that spent it pauses or fails, what a paused cell continues, and which host calls each stop allows.

[Protocol](../../src/cell/cellrun.zig) · [Model](Cellrun.tla) · [Fuel proof](Fuel.lean) · [Simulation](../../tests/sim/zjs.zig)

The [cell](../../src/cell/cell.zig) reports each engine call's outcome to `step` and carries out its plan. The simulation runs real cells under this protocol.

Status: approved by jxom on {{date:2026-12-08}}, with the design choices below as written. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **Runs.** A run is one engine call: the cell's module, the prelude's `resolve` for a settled nested call, or the job queue. A module or resolve run that returns a value runs the jobs next on the fuel it left. The drained jobs leave the module pending, fulfilled, or rejected, and the cell waits, is done, or fails.
- **Slices.** With a slice, a run gets `min(slice, left)` fuel and the rest of the budget as overdraft. The engine stops a run between two instructions once its fuel is spent (`js.proceed`). A regular expression match cannot stop midway, so it spends the overdraft past the fuel. A sliced run therefore spends exactly what an unsliced run spends.
- **Pause or fail.** A run that stopped on its fuel pauses while budget is left. Once none is left, the cell fails with `the cell ran past its step budget`, the text quickjs-ng's cell reports.
- **Host calls.** A paused cell takes `proceed` and continues the stage it stopped in. A waiting cell takes `resolve`. The host may write a snapshot at any stop, and thaw it in another process after a crash. Every other call is refused and changes nothing.

## What djs and quickjs-ng do

- **djs** suspends at any instruction and snapshots a run that waits on its host (earendil-works/djs `21eda41a`, `ARCH.md` G6 and G7). Its fuel is deterministic. This core keeps both and adds slices, so a host can bound the time between two stops without changing what a cell computes.
- **quickjs-ng** has no slices or snapshots. Its interrupt handler failed a cell after its budget of checks in the cell zembed ran on it, which the unsliced run matched step for step.

## The model

A cell is `idle`, `running`, or at a stop: `paused`, `waiting`, `done`, or `failed`. The engine spends one unit per step, from its fuel and then, for a match, from its overdraft. A run returns a value, throws, exits, or stops once its fuel is spent. `engineAt` is the stage the engine stopped in at a pause, which a snapshot keeps with the heap, so a thaw restores it.

`Snapshot` saves the cell at a paused or waiting stop, and `Thaw` restores the last snapshot after a crash, at most `MaxCrashes` times. The host settles at most `MaxResolves` calls, and the jobs leave the module waiting only on calls the host may still settle. Host calls and runs are fair, and crashes and spends are not.

`cellrun.cfg` has a budget of 4 in slices of 2, one call, and one crash. `cellrun-whole.cfg` has no slices, and `cellrun-tight.cfg` has slices of 1 with two calls and two crashes. `cellrun-lab.cfg` is the lab's walk, with a budget of 3 in slices of 1.

## Laws

- **C1. A run never holds more fuel than a slice, when the cell runs in slices.** Inv `FuelBounded`. Mutation `spec:fuel_past_slice`, `code:fuel_past_slice`. Test `sim:zjs`.
- **C2. The fuel the engine holds, its overdraft, and what it spent make the budget, across pauses, snapshots, and thaws.** Inv `BudgetConserved`. Mutation `spec:lose_overdraft`, `code:lose_overdraft`. Test `sim:zjs`.
- **C3. A paused cell has budget left, and a cell fails on its budget only when none is left.** Inv `PauseIffBudget`. Mutation `spec:pause_without_budget`, `code:pause_without_budget`. Test `sim:zjs`.
- **C4. A host call happens only at a stop that allows it: a settlement while waiting, a proceed while paused, and a snapshot at a stop. The cell refuses any other and changes nothing.** Inv `OnlyAtStops`. Mutation `spec:resolve_while_paused`, `code:resolve_while_paused`. Test `sim:zjs`.
- **C5. A paused cell continues the stage the engine stopped in, also after a thaw.** Inv `ResumesStage`. Mutation `spec:forget_stage`, `code:forget_stage`. Test `sim:zjs`.
- **C6. An ended cell stays ended.** Property `EndsAreFinal`. Mutation `spec:proceed_after_end`, `code:proceed_after_end`. Test `sim:zjs`.
- **C7. Every cell ends.** Property `CellEnds` under weak fairness of the host's calls and the engine's returns. Mutation `spec:slice_zero_starves`, `code:slice_zero_starves`. Test `sim:zjs`.

Three witnesses show the design configs are not vacuous: a thawed cell ends done (`WitnessThawThenDone`), a sliced cell fails on its budget (`WitnessBudgetFail`), and a thawed cell pauses in its jobs (`WitnessPausedJobs`). Spec mutation `thaw_loses_stage` shows that C5 also catches a thaw that forgets the stage.

## What the cell and the sim do with it

- **The engine keeps its own stop.** `js.proceed` continues the call or job run the engine stopped in, from `Vm.paused`, which the snapshot keeps. The core's stage tells the cell how to read the outcome: a module's value is its promise, and a resolve's `false` names an unknown call.
- **The sim checks the composition.** `tests/sim/zjs.zig` runs each cell unsliced, then in drawn slices with snapshots, thaws, and forced collections at random stops, and requires the same completions byte for byte. It also sends the refused calls at random stops.

## Design choices

- **The overdraft, not a resumable match.** A match could save its backtrack stack and stop midway. That would put the regular expression scratch in every snapshot, and the overdraft keeps the budget exact without it.
- **Slices in the host, not in the engine.** The engine already stops between any two instructions. The cell picks the slice per run, so a host may widen it at any stop, as the sim does.
