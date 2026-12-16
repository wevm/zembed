------------------------------- MODULE Abi -------------------------------
EXTENDS Naturals, FiniteSets
CONSTANTS Bug, Cap

\* One root job and the child that its nested js.exec call runs. Token 1 is that internal
\* call. Tokens 2 and 3 are host calls of the root and of the child.
Tokens == 1..3
Owner(t) == IF t = 3 THEN "child" ELSE "root"
Internal(t) == t = 1
Done == {"none", "settled", "dead"}

VARIABLES state, reports, settles, phase, cancelled, snapped
vars == <<state, reports, settles, phase, cancelled, snapped>>

Made(j) == {t \in Tokens : Owner(t) = j /\ state[t] # "none"}
Used == Cardinality({t \in Tokens : state[t] # "none"})
\* The child lives while the root's internal call runs and no cancel reached either job.
Alive(j) ==
    /\ j \notin cancelled
    /\ j = "child" => state[1] = "running" /\ "root" \notin cancelled
Cancelled(t) == Owner(t) \in cancelled \/ (Owner(t) = "child" /\ "root" \in cancelled)
Finishable == state[1] = "running" /\ state[3] \in Done

Init ==
    /\ state = [t \in Tokens |-> "none"]
    /\ reports = [t \in Tokens |-> 0]
    /\ settles = [t \in Tokens |-> 0]
    /\ phase = "core" /\ cancelled = {} /\ snapped = "no"

\* A job makes a call while the core steps. Every call in the tree draws on one budget.
Make(t) ==
    /\ phase = "core" /\ state[t] = "none" /\ Alive(Owner(t))
    /\ IF Bug = "local" THEN Cardinality(Made(Owner(t))) < Cap ELSE Used < Cap
    /\ state' = [state EXCEPT ![t] = "new"]
    /\ UNCHANGED <<reports, settles, phase, cancelled, snapped>>
Run ==
    /\ phase = "core" /\ state[1] = "new"
    /\ state' = [state EXCEPT ![1] = "running"]
    /\ UNCHANGED <<reports, settles, phase, cancelled, snapped>>
Finish ==
    /\ phase = "core" /\ Finishable
    /\ state' = [state EXCEPT ![1] = "settled"]
    /\ UNCHANGED <<reports, settles, phase, cancelled, snapped>>
\* A host call enters the step's work once.
Report(t) ==
    /\ phase = "core" /\ ~Internal(t)
    /\ state[t] = "new" \/ (Bug = "dup" /\ state[t] = "reported")
    /\ state' = [state EXCEPT ![t] = "reported"]
    /\ reports' = [reports EXCEPT ![t] = @ + 1]
    /\ UNCHANGED <<settles, phase, cancelled, snapped>>
\* The step returns once only host work remains.
Return ==
    /\ phase = "core"
    /\ Bug = "early" \/ (state[1] # "new" /\ ~Finishable)
    /\ Bug = "drop" \/ \A t \in Tokens : Internal(t) \/ state[t] # "new"
    /\ phase' = "host"
    /\ UNCHANGED <<state, reports, settles, cancelled, snapped>>
\* A settle of a dead, settled or unknown token is refused and changes nothing.
Settle(t) ==
    /\ phase = "host" /\ ~Internal(t)
    /\ state[t] = "reported" \/ (Bug = "twice" /\ state[t] = "settled")
    /\ state' = [state EXCEPT ![t] = "settled"]
    /\ settles' = [settles EXCEPT ![t] = @ + 1]
    /\ phase' = "core"
    /\ UNCHANGED <<reports, cancelled, snapped>>
\* Cancel reaches the job and its descendants. Their open calls die, and the next step
\* reports the change.
Cancel(j) ==
    /\ phase = "host" /\ j \notin cancelled
    /\ LET gone == cancelled \cup {j} \cup
               (IF j = "root" /\ Bug # "orphan" THEN {"child"} ELSE {})
       IN /\ cancelled' = gone
          /\ state' = [t \in Tokens |->
               IF Owner(t) \in gone /\ state[t] \notin Done THEN "dead" ELSE state[t]]
    /\ phase' = "core"
    /\ UNCHANGED <<reports, settles, snapped>>
\* A host snapshots a job only between steps, while no child lends its budget.
Snapshot ==
    /\ phase = "host" /\ snapped = "no"
    /\ state[1] # "running" \/ Bug = "busy"
    /\ snapped' = IF state[1] = "running" THEN "busy" ELSE "clean"
    /\ UNCHANGED <<state, reports, settles, phase, cancelled>>

Next ==
    \/ \E t \in Tokens : Make(t) \/ Report(t) \/ Settle(t)
    \/ Run \/ Finish \/ Return \/ Snapshot
    \/ \E j \in {"root", "child"} : Cancel(j)
    \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars

Once == \A t \in Tokens : reports[t] <= 1
Reported == phase = "host" => \A t \in Tokens : Internal(t) \/ state[t] # "new"
SettledOnce == \A t \in Tokens : settles[t] <= 1
Stopped == \A t \in Tokens : Cancelled(t) => state[t] \in Done
Quiet == phase = "host" => state[1] # "new" /\ ~Finishable
Clean == snapped # "busy"
Budget == Used <= Cap
NoChildCall == state[3] # "reported"
NoDeadChild == state[3] # "dead"
NoSnapshot == snapped = "no"
=============================================================================
