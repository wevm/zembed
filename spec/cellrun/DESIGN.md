# cellrun

The Code Mode run protocol assigns fuel to each run and decides when a cell pauses, resumes, or fails. Each stop allows specific host calls.

`src/cell/cellrun.zig` is the pure `step`, and `Cellrun.tla` is its model. `src/cell/cell.zig` reports each engine call's outcome to it and carries out its plan. `tests/sim/zjs.zig` runs real cells under it.

Status: approved by jxom on {{date:2026-12-08}}, with the design choices below as written. A machine checks each law, and a change to a law reopens its spec, code, and mutations.

## The behavior this core follows

- **Runs.** One engine call runs the module, the prelude's `resolve` for a settled nested call, or the job queue. When the module or `resolve` returns a value, jobs consume the remaining fuel. A pending, fulfilled, or rejected module makes the cell wait, finish, or fail respectively.
- **Slices.** The engine assigns `min(slice, left)` fuel and reserves the rest as overdraft. It stops between instructions on fuel exhaustion. A regular expression match cannot stop midway, so it draws on the overdraft. Sliced and unsliced runs spend identical amounts.
- **Pause or fail.** On fuel exhaustion, the cell pauses if any budget remains. Otherwise it fails with `the cell ran past its step budget`, the same message as quickjs-ng's cell.
- **Host calls.** A paused cell accepts `proceed` to resume its stage. A waiting cell accepts `resolve`. The host may snapshot any stop and thaw it in another process after a crash. The cell refuses other calls without changes.

## What djs and quickjs-ng do

- **djs** suspends at any instruction and snapshots a run that waits on its host (earendil-works/djs `21eda41a`, `ARCH.md` G6 and G7). Its fuel is deterministic. This core keeps both and adds slices, so a host can bound the time between two stops without changing what a cell computes.
- **quickjs-ng** has no slices or snapshots. Its interrupt handler failed the cell after a fixed budget of checks. The unsliced run matched those checks step for step.

## The model

A cell is `idle`, `running`, or at a stop: `paused`, `waiting`, `done`, or `failed`. Each step costs one unit of fuel or, during a match, overdraft. A run returns a value, throws, exits, or exhausts its fuel.

`Snapshot` saves a paused or waiting cell, including the heap and the stage `engineAt`. After a crash, `Thaw` restores the last snapshot up to `MaxCrashes` times.

The host settles up to `MaxResolves` calls. Jobs leave the module waiting only on calls the host may still settle. Fairness applies to host calls and runs, but excludes crashes and spends.

`cellrun.cfg` has a budget of 4 in slices of 2, one call, and one crash. `cellrun-whole.cfg` has no slices, and `cellrun-tight.cfg` has slices of 1 with two calls and two crashes. `cellrun-lab.cfg` is the lab's walk, with a budget of 3 in slices of 1.

## Laws

- **C1. A run never holds more fuel than a slice, when the cell runs in slices.** Inv `FuelBounded`. Mutation `spec:fuel_past_slice`, `code:fuel_past_slice`. Test `sim:zjs`.
- **C2. The fuel the engine holds, its overdraft, and what it spent make the budget, across pauses, snapshots, and thaws.** Inv `BudgetConserved`. Mutation `spec:lose_overdraft`, `code:lose_overdraft`. Test `sim:zjs`.
- **C3. A paused cell has budget left, and a cell fails on its budget only when none remains.** Inv `PauseIffBudget`. Mutation `spec:pause_without_budget`, `code:pause_without_budget`. Test `sim:zjs`.
- **C4. The host may settle while waiting, proceed while paused, and snapshot at any stop. The cell refuses other calls without changes.** Inv `OnlyAtStops`. Mutation `spec:resolve_while_paused`, `code:resolve_while_paused`. Test `sim:zjs`.
- **C5. A paused cell continues the stage the engine stopped in, also after a thaw.** Inv `ResumesStage`. Mutation `spec:forget_stage`, `code:forget_stage`. Test `sim:zjs`.
- **C6. An ended cell stays ended.** Property `EndsAreFinal`. Mutation `spec:proceed_after_end`, `code:proceed_after_end`. Test `sim:zjs`.
- **C7. Every cell ends.** Property `CellEnds` under weak fairness of the host's calls and the engine's returns. Mutation `spec:slice_zero_starves`, `code:slice_zero_starves`. Test `sim:zjs`.

Three witnesses rule out vacuous results. A thawed cell finishes (`WitnessThawThenDone`) or pauses in its jobs (`WitnessPausedJobs`). A sliced cell exhausts its budget (`WitnessBudgetFail`). Mutation `thaw_loses_stage` checks that C5 catches a thaw that forgets the stage.

## What the cell and the sim do with it

- **The engine keeps its own stop.** `js.proceed` resumes the call or job from the snapshot's `Vm.paused`. The stage determines how the cell reads the outcome. A module returns its promise, while `false` from `resolve` signals an unknown call.
- **The sim checks the composition.** `tests/sim/zjs.zig` compares unsliced and randomly sliced completions byte for byte. It takes snapshots, thaws cells, forces collections, and tries invalid calls at random stops.

## Design choices

- **The overdraft, not a resumable match.** A match could save its backtrack stack and stop midway. That would put the regular expression scratch in every snapshot, and the overdraft keeps the budget exact without it.
- **Slices in the host, not in the engine.** The engine already stops between any two instructions. The cell picks the slice per run, so a host may widen it at any stop, as the sim does.
