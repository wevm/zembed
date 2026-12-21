------------------------------- MODULE Cellrun -------------------------------
(***************************************************************************)
(* The run protocol of a Code Mode cell on the zembed engine    *)
(* (`src/cell/cellrun.zig`) and the world around it. A cell runs its       *)
(* module, then its jobs, and stops: paused when a slice's fuel ran out    *)
(* with budget left, waiting on nested calls, blocked inside a            *)
(* synchronous host call, done, or failed. The host continues a paused    *)
(* cell, settles a call of a waiting one, answers a blocked one, and may  *)
(* write a snapshot at a stop and thaw it after a crash.                   *)
(*                                                                         *)
(* The engine spends one unit of fuel per step. Once a run's fuel is      *)
(* spent it stops between two instructions, except that a regular         *)
(* expression match may spend the overdraft first. The engine's own stage *)
(* at a pause is `engineAt`, which a snapshot keeps with the heap, so a   *)
(* thaw restores it. Bug selects one planted defect, and check.tsv names  *)
(* the law that must catch it.                                            *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Budget, Slice, MaxResolves, MaxCrashes, Bug

Bugs == {"none", "fuel_past_slice", "lose_overdraft", "pause_without_budget",
         "resolve_while_paused", "forget_stage", "proceed_after_end", "slice_zero_starves",
         "thaw_loses_stage", "answer_reruns"}

ASSUME /\ Budget \in 1..8 /\ Slice \in 0..Budget /\ MaxResolves \in 0..3
       /\ MaxCrashes \in 0..3 /\ Bug \in Bugs

Phases == {"idle", "running", "paused", "waiting", "blocked", "done", "failed"}
Stages == {"none", "module", "resolve", "jobs"}
Kinds  == {"none", "start", "proceed", "resolve", "snapshot", "thaw"}
Ended  == {"done", "failed"}

Min(a, b) == IF a < b THEN a ELSE b

VARIABLES
    phase,     \* the cell's stop, or running
    stage,     \* what the run is, and what a paused cell continues
    fuel,      \* fuel the engine holds
    overdraft, \* fuel only a match may spend past `fuel`
    spent,     \* fuel the engine spent (history)
    reason,    \* why the cell failed: "budget" or "none"
    engineAt,  \* the stage the engine stopped in at the last pause
    resumed,   \* every proceed ran the stage the engine stopped in (history)
    answered,  \* every answer to a blocked call ran the stage it blocked in (history)
    lastHost,  \* the last host call and the phase it was made in (history)
    resolves,  \* nested calls the host settled
    saved,     \* the last snapshot, as a sequence of at most one record
    crashes,   \* thaws so far
    thawed     \* some thaw happened (history)

vars == <<phase, stage, fuel, overdraft, spent, reason, engineAt, resumed, answered, lastHost,
          resolves, saved, crashes, thawed>>

Init == /\ phase = "idle" /\ stage = "none" /\ fuel = Budget /\ overdraft = 0 /\ spent = 0
        /\ reason = "none" /\ engineAt = "none" /\ resumed = TRUE /\ answered = TRUE
        /\ lastHost = [kind |-> "none", at |-> "idle"] /\ resolves = 0 /\ saved = <<>>
        /\ crashes = 0 /\ thawed = FALSE

\* C1, C2: one slice of the budget left, or all of it, and the rest as the overdraft.
Refuel(left) == CASE Bug = "fuel_past_slice" -> left
                  [] Bug = "slice_zero_starves" -> Min(Slice, left)
                  [] Slice = 0 -> left
                  [] OTHER -> Min(Slice, left)

\* The host runs `st` with fresh fuel.
Begin(st, kind) ==
    LET left == fuel + overdraft
        now == Refuel(left)
    IN /\ phase' = "running" /\ stage' = st
       /\ fuel' = now
       /\ overdraft' = IF Bug = "lose_overdraft" THEN 0 ELSE left - now
       /\ lastHost' = [kind |-> kind, at |-> phase]

Keep == UNCHANGED <<spent, reason, engineAt, saved, crashes, thawed>>

Start == /\ phase = "idle"
         /\ Begin("module", "start") /\ Keep /\ UNCHANGED <<resolves, resumed, answered>>

\* C4, C5: only a paused cell proceeds, and it continues the stage it stopped in.
Proceed == /\ \/ phase = "paused"
              \/ Bug = "proceed_after_end" /\ phase \in Ended
           /\ LET st == IF Bug = "forget_stage" THEN "module" ELSE stage
              IN Begin(st, "proceed") /\ resumed' = (resumed /\ st = engineAt)
           /\ Keep /\ UNCHANGED <<resolves, answered>>

\* C4: a nested call settles only while the cell waits.
Resolve == /\ \/ phase = "waiting"
              \/ Bug = "resolve_while_paused" /\ phase = "paused"
           /\ resolves < MaxResolves
           /\ Begin("resolve", "resolve") /\ Keep /\ resolves' = resolves + 1
           /\ UNCHANGED <<resumed, answered>>

\* C8: the answer to a blocked call continues the stage the call blocked in.
Answer == /\ phase = "blocked"
          /\ LET st == IF Bug = "answer_reruns" THEN "resolve" ELSE stage
             IN Begin(st, "resolve") /\ answered' = (answered /\ st = engineAt)
          /\ Keep /\ resolves' = resolves + 1 /\ UNCHANGED resumed

\* The engine spends fuel, and a match the overdraft once the fuel is gone.
SpendFuel == /\ phase = "running" /\ fuel > 0
             /\ fuel' = fuel - 1 /\ spent' = spent + 1
             /\ UNCHANGED <<phase, stage, overdraft, reason, engineAt, resumed, answered,
                            lastHost, resolves, saved, crashes, thawed>>

SpendOverdraft == /\ phase = "running" /\ fuel = 0 /\ overdraft > 0
                  /\ overdraft' = overdraft - 1 /\ spent' = spent + 1
                  /\ UNCHANGED <<phase, stage, fuel, reason, engineAt, resumed, answered,
                                 lastHost, resolves, saved, crashes, thawed>>

Halt(p, r) == /\ phase' = p /\ stage' = "none" /\ reason' = r
              /\ UNCHANGED <<fuel, overdraft, spent, engineAt, resumed, answered, lastHost,
                             resolves, saved, crashes, thawed>>

\* The module or a resolve returned, and the jobs run on the fuel it left.
ReturnValue == /\ phase = "running" /\ stage \in {"module", "resolve"}
               /\ stage' = "jobs"
               /\ UNCHANGED <<phase, fuel, overdraft, spent, reason, engineAt, resumed, answered,
                              lastHost, resolves, saved, crashes, thawed>>

\* The jobs drained, and the module waits, ended, or failed. It waits only on calls the host
\* may still settle.
DrainPending == phase = "running" /\ stage = "jobs" /\ resolves < MaxResolves
                /\ Halt("waiting", "none")
DrainFulfilled == phase = "running" /\ stage = "jobs" /\ Halt("done", "none")
DrainRejected == phase = "running" /\ stage = "jobs" /\ Halt("failed", "none")

\* C3: a run that spent its fuel pauses while budget is left, and fails once none is.
OutOfFuel ==
    /\ phase = "running" /\ fuel = 0
    /\ IF overdraft > 0 \/ Bug = "pause_without_budget"
       THEN /\ phase' = "paused" /\ engineAt' = stage
            /\ UNCHANGED <<stage, fuel, overdraft, spent, reason, resumed, answered, lastHost,
                           resolves, saved, crashes, thawed>>
       ELSE Halt("failed", "budget")

\* A synchronous host call waits on the host between two instructions. Its fuel stays unspent,
\* and the host's answer, which counts as a settled call, continues the run.
Block == /\ phase = "running" /\ resolves < MaxResolves
         /\ phase' = "blocked" /\ engineAt' = stage
         /\ UNCHANGED <<stage, fuel, overdraft, spent, reason, resumed, answered, lastHost,
                        resolves, saved, crashes, thawed>>

Threw == phase = "running" /\ Halt("failed", "none")
Exited == phase = "running" /\ Halt("done", "none")

\* C4: a snapshot at a stop that is not an end, between two runs.
Snapshot ==
    /\ phase \in {"paused", "waiting", "blocked"}
    /\ saved' = <<[phase |-> phase, stage |-> stage, fuel |-> fuel, overdraft |-> overdraft,
                   spent |-> spent, engineAt |-> engineAt, resolves |-> resolves]>>
    /\ lastHost' = [kind |-> "snapshot", at |-> phase]
    /\ UNCHANGED <<phase, stage, fuel, overdraft, spent, reason, engineAt, resumed, answered,
                   resolves, crashes, thawed>>

\* A crash kills the host before the cell ends, and a new host thaws the last snapshot.
Thaw ==
    /\ saved # <<>> /\ phase \notin Ended /\ crashes < MaxCrashes
    /\ LET s == saved[1] IN
       /\ phase' = s.phase
       /\ stage' = IF Bug = "thaw_loses_stage" /\ s.phase \in {"paused", "blocked"}
                   THEN "module" ELSE s.stage
       /\ fuel' = s.fuel /\ overdraft' = s.overdraft /\ spent' = s.spent
       /\ engineAt' = s.engineAt /\ resolves' = s.resolves
       /\ lastHost' = [kind |-> "thaw", at |-> s.phase]
    /\ crashes' = crashes + 1 /\ thawed' = TRUE
    /\ UNCHANGED <<reason, resumed, answered, saved>>

\* An ended cell does nothing more.
Rest == phase \in Ended /\ UNCHANGED vars

Engine == SpendFuel \/ SpendOverdraft \/ ReturnValue \/ DrainPending \/ DrainFulfilled
          \/ DrainRejected \/ OutOfFuel \/ Block \/ Threw \/ Exited

Next == Start \/ Proceed \/ Resolve \/ Answer \/ Engine \/ Snapshot \/ Thaw \/ Rest

\* The host starts, continues, settles, and answers the cell, and a run returns.
Fairness == WF_vars(Start) /\ WF_vars(Proceed) /\ WF_vars(Resolve) /\ WF_vars(Answer)
            /\ WF_vars(Engine)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK == /\ phase \in Phases /\ stage \in Stages /\ fuel \in 0..Budget
          /\ overdraft \in 0..Budget /\ spent \in 0..Budget /\ reason \in {"none", "budget"}
          /\ engineAt \in Stages /\ resumed \in BOOLEAN /\ answered \in BOOLEAN
          /\ lastHost \in [kind : Kinds, at : Phases] /\ resolves \in 0..MaxResolves
          /\ Len(saved) <= 1 /\ crashes \in 0..MaxCrashes /\ thawed \in BOOLEAN

\* C1. A run never holds more fuel than a slice, when the cell runs in slices.
FuelBounded == phase = "running" /\ Slice > 0 => fuel <= Slice

\* C2. Fuel is only spent: what the engine holds, its overdraft, and what it spent make the
\* budget, across pauses, snapshots, and thaws.
BudgetConserved == spent + fuel + overdraft = Budget

\* C3. A paused cell has budget left, and a cell fails on its budget only when none is left.
PauseIffBudget == /\ phase = "paused" => fuel + overdraft > 0
                  /\ reason = "budget" => fuel + overdraft = 0

\* C4. Each host call happened at a stop that allows it: a settlement while waiting or blocked,
\* a proceed while paused, and a snapshot while paused, waiting, or blocked.
OnlyAtStops == /\ lastHost.kind = "resolve" => lastHost.at \in {"waiting", "blocked"}
               /\ lastHost.kind = "proceed" => lastHost.at = "paused"
               /\ lastHost.kind = "snapshot" => lastHost.at \in {"paused", "waiting", "blocked"}

\* C5. A paused cell continues the stage the engine stopped in, also after a thaw.
ResumesStage == /\ resumed
                /\ phase = "paused" => stage = engineAt

\* C8. A blocked cell continues the stage its call blocked in, only on that call's answer, also
\* after a thaw.
AnswerResumes == /\ answered
                 /\ phase = "blocked" => stage = engineAt

\* C6. An ended cell stays ended.
EndsAreFinal == [][(phase \in Ended) => (phase' = phase)]_vars

\* C7. Every cell ends.
CellEnds == <>(phase \in Ended)

\* Witnesses: each must be violated, which shows the design configs reach the case.
WitnessThawThenDone == ~(thawed /\ phase = "done")
WitnessBudgetFail == reason # "budget"
WitnessPausedJobs == ~(phase = "paused" /\ stage = "jobs" /\ thawed)
WitnessBlockedThaw == ~(phase = "blocked" /\ thawed)
=============================================================================
