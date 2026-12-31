# JS-018. Cells

**A cell is a resumable unit of execution with one step budget across module evaluation, host calls and job processing.**

## Motivation

The host controls when execution yields. The program's work determines when the budget expires. Changing the scheduling policy must preserve the cost of the same sequence of engine steps.

A stop also transfers control to the host. The protocol must distinguish a suspended instruction stream from a pending external result. Resuming the wrong operation can repeat a side effect or discard a continuation.

## Design

### Session turns

A session starts a new run protocol for each script. The script shares the realm's global lexical environment and permits top-level `await`. Each live closure retains its script text on the heap. A checkpoint preserves both bindings and source text.

Resume continues the same run with its remaining fuel. Only a drained turn permits fresh source, including after a syntax error or ordinary rejection. Outstanding calls delay completion even if the script drops their promises. Exhaustion requires an earlier checkpoint.

### Phase and stage

The **phase** determines which events the cell accepts. The **stage** identifies the engine operation in progress: module evaluation, settlement of a host call, or a job drain. Only a running or paused cell retains a stage.

| Phase | Accepted event | Effect |
| --- | --- | --- |
| `idle` | `start` | Enter the module stage. |
| `running` | `ran` | Interpret the engine outcome in the current stage. |
| `paused` | `proceed` | Continue the saved stage. |
| `waiting` | `resolve` | Enter the settlement stage for a nested call. |
| `blocked` | `resolve` | Continue the saved stage with the blocked call's answer. |
| `done`, `failed` | No execution event | Retain the terminal phase. |

`snapshot` is an additional event in every stopped phase: `paused`, `waiting`, `blocked`, `done` and `failed`. It writes state without advancing execution. The protocol refuses all other phase and event combinations without changing state.

### Fuel accounting

Let $L$ be the remaining budget and $S$ the configured slice. Each start, proceed or settlement partitions $L$ into immediately available fuel $F$ and overdraft $O$.

With slicing disabled, $F=L$. Otherwise $F=\min(S,L)$. In both cases $O=L-F$.
The split changes how soon the host regains control, while the total stays fixed:

$$
\text{initial budget}=\text{spent}+F+O.
$$

An instruction boundary permits a stop. A regular expression match cannot suspend internally and may consume overdraft. The slice therefore limits the initial fuel grant, not elapsed time or the maximum cost of an indivisible operation.

On fuel exhaustion, a positive remainder produces `paused` and preserves the stage. A zero remainder produces `failed` with the budget error. Restoring a snapshot restores the accounting state at that stop.

### Completion

A normal return from module evaluation or settlement starts the job drain without a new fuel grant. After the drain, a pending module promise yields `waiting`, fulfillment yields `done`, and rejection yields `failed`.

An unknown call ID returns the cell to `waiting`. An explicit exit produces `done`. An uncaught exception or an out-of-memory outcome produces `failed`.

```mermaid
flowchart TD
    I[Idle] -->|Start| M[Evaluate module]
    M -->|Return| J[Drain jobs]
    J -->|Queue empty| P{Module promise}
    P -->|Pending| W[Waiting]
    W -->|Resolve known call| S[Settle call]
    S -->|Return without refill| J
    P -->|Fulfilled| D[Done]
    P -->|Rejected| F[Failed]
```

A fuel pause can interrupt any of the three running stages. `proceed` resumes that
stage, so it never substitutes a new settlement for an interrupted one.

### Blocked calls

A synchronous host call, such as Node's `readFileSync` or a `sync` tool, returns its
answer inside one instruction. When the host cannot answer at once, the native
reports the call and fails with `NeedHost`. The run loop restores the instruction's
fuel and stops as a fuel pause does, so the call has spent nothing.

The cell then enters `blocked` and keeps the stage. The prelude gives the call the
next call ID and adds it to the stop's report, after the run's earlier effects. The
call's ID waits in slot 16, which a snapshot keeps with the stopped frames.

```text
 guest: const n = fs.readFileSync('a')        host
   native asks the host ---------------------> pending
   NeedHost: fuel back, run stops
   blocked, report: call 7 fs.load ---------> journals call 7
                                       <----- resolve 7
   slot 16 holds [{"value":null}], stage continues
   native runs again with the answer ------> answers from the loaded backend
   n holds the bytes, the run goes on
```

The answer to the blocked call continues the saved stage with a fresh grant, as
`proceed` does. The call runs again and reads the answer from slot 16, so the host
never receives the original request twice. An answer to another call while the cell
is blocked waits in the cell, outside the heap. The cell settles those answers in
arrival order once it waits again, and the last stop reports every effect since the
block. A snapshot refuses while such answers wait.

### Process boundary

The [native process](../../../src/cell/main.zig) exposes a narrower protocol than `Cell`.
Each line carries one JSON request. A string identifies the cell. A numeric call ID
selects one outstanding request within that cell. The optional start context is itself
a string containing JSON.

Start defaults to JavaScript. `"language":"ts"` selects [type erasure](../003-compiler/README.md)
for the initial module only. Dynamic code remains JavaScript. A thaw resumes compiled
code without parsing the original source again.

Settlement requires compact framing. The process extracts the result bytes between
the first `,"value":` and the last `,"failed":` rather than serializing a parsed value.
The sender must preserve those delimiters and field order. Whitespace that separates a
comma from the following field name can change the result even in valid JSON.

Only a wait can return a snapshot here. The process omits it if the writer fails or
the record exceeds 8 MiB before Base64 encoding.

On thaw, the [prelude](../../../src/cell/prelude.js) reports all pending calls and the
cell's own stores, with empty output. It does not repeat earlier output or settle any call.

## Laws and invariants

`C` identifies **cell protocol** laws. The number is a stable reference shared by the model, implementation and tests. C1 through C5 and C8 are state invariants. C6 constrains transitions out of terminal states. C7 concerns eventual termination.

- **C1. A run never holds more fuel than a slice, when the cell runs in slices.** Inv `FuelBounded`. Mutation `spec:fuel_past_slice`, `code:fuel_past_slice`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.
- **C2. The fuel the engine holds, its overdraft, and what it spent make the budget, across pauses, snapshots, and thaws.** Inv `BudgetConserved`. Mutation `spec:lose_overdraft`, `code:lose_overdraft`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.
- **C3. A paused cell has budget left, and a cell fails on its budget only when none remains.** Inv `PauseIffBudget`. Mutation `spec:pause_without_budget`, `code:pause_without_budget`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.
- **C4. The host may settle while waiting, proceed while paused, and snapshot at any stop. The cell refuses other calls without changes.** Inv `OnlyAtStops`. Mutation `spec:resolve_while_paused`, `code:resolve_while_paused`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.
- **C5. A paused cell continues the stage the engine stopped in, also after a thaw.** Inv `ResumesStage`. Mutation `spec:forget_stage`, `code:forget_stage`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.
- **C6. An ended cell stays ended.** Property `EndsAreFinal`. Mutation `spec:proceed_after_end`, `code:proceed_after_end`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.
- **C7. Every cell ends.** Property `CellEnds` under weak fairness of the host's calls and the engine's returns. Mutation `spec:slice_zero_starves`, `code:slice_zero_starves`. Test `sim:zembed`, `blood:cell/run_protocol_tests#the design without slices: cellrun-whole.cfg`.
- **C8. A blocked cell continues the stage its call blocked in, only on that call's answer, also after a thaw.** Inv `AnswerResumes`. Mutation `spec:answer_reruns`, `code:answer_reruns`. Test `sim:durability`, `blood:cell/run_protocol_tests#the design keeps every law, and step follows it: cellrun.cfg`.

## Alternatives

A resumable regular expression matcher could enforce a tighter scheduling interval. It would require the continuation and snapshot formats to represent the matcher's backtracking state. Overdraft keeps that state private to the match while preserving the total charge.

An engine-wide slice policy would couple dispatch to the host's scheduling decisions. The protocol instead partitions fuel at each entry and reuses the engine's instruction-boundary stops.

## Verification

- **Fuel equivalence.** [Lean `sliced_matches_unsliced`](lean/Fuel.lean) proves equal outcomes for every finite list of modeled steps, every budget and every positive slice. It assumes the same step sequence. It does not prove that Zig charges each instruction correctly.
- **Model conformance.** The [fuel lab](../../../tests/labs/fuel_lab.zig) compares the executable model with the Zig protocol over 47,775 cases. The [protocol lab](../../../tests/labs/cellrun_lab.zig) checks transitions against the cell state graph.
- **Bounded termination.** The [TLA+ model](tla/Cellrun.tla) assumes weak fairness for host calls and engine returns, not crashes or spends. The [base configuration](tla/cellrun.cfg) allows four fuel units, slices of two, one settlement and one crash. C7 excludes a host that withholds a result indefinitely.
- **Witnesses.** The [verdict table](tla/check.tsv) checks that thaw can lead to completion or another pause during jobs. A separate witness reaches budget failure. The `thaw_loses_stage` mutation tests C5 across a crash.
- **Simulation.** The [shared runner](../../../tests/sim/zembed.zig) compares reference execution with three schedules per seed, including slices, snapshots, restores and collections. [Cell mutations](dst/zembed_cell.mutations.json) include loss of the saved stage. These schedules do not enumerate every interruption.
- **Process framing.** The [session driver](../../../bench/sessions.zig) sends compact settlements. Its parallel case settles 64 calls in reverse order and checks a weighted sum. It does not test arbitrary JSON layouts.

```sh
# Check the model and walk its state graph with the engine.
zig build spec lab -Dpackets=cellrun -Dtla2tools="$JAR" -Djava="$(command -v java)"

# Check the Lean models and replay the simulation.
zig build proofs -Dlean="$(command -v lean)"
zig build sim
```

On Rust's `wasm32-unknown-unknown` target, install [`WasmHost`](../../../bindings/rust/examples/cell.rs) with two clocks and a seed source before a manual cell starts. Drive timers through `runtime.js.spawn` and `Cell::resolve`. On this target `exec` and `Session::exec` return `Error::Timer` for pending timers.

## References

- [Protocol](../../../src/cell/cellrun.zig): `State`, `Event`, `refuel`, `step`, `ran`
- [Cell host](../../../src/cell/cell.zig) and [job queue](../011-promises/README.md)
- [Model mutations and verdicts](tla/check.tsv) and [implementation mutations](tla/mutations.json)

jxom approved laws C1 to C7 on 2026-12-08. A change to a law reopens its model, code and mutations.

### Research

[Session bindings and suspended calls in JavaScript checkpoints](research/README.md)

[Specs](../../README.md)
