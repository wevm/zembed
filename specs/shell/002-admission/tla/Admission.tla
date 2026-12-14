---------------------------- MODULE Admission ----------------------------
CONSTANT Bug
VARIABLES checked, supported, denied, execute, plan
vars == <<checked, supported, denied, execute, plan>>

Init == /\ checked = FALSE
        /\ supported = FALSE
        /\ denied = FALSE
        /\ execute = FALSE
        /\ plan = "pending"

\* One preflight covers the entire script, never just its first command.
Preflight == /\ ~checked
             /\ checked' = TRUE
             /\ supported' \in BOOLEAN
             /\ denied' \in BOOLEAN
             /\ execute' \in BOOLEAN
             /\ UNCHANGED plan

Decide == /\ checked
          /\ plan = "pending"
          /\ plan' = CASE ~execute -> IF Bug = "runInspect" THEN "dispatch" ELSE "inspect"
                        [] execute /\ denied ->
                              IF Bug = "missDenial" /\ ~supported THEN "reject" ELSE "deny"
                        [] execute /\ ~denied /\ ~supported ->
                              IF Bug = "runUnknown" THEN "dispatch" ELSE "reject"
                        [] OTHER -> IF Bug = "block" THEN "reject" ELSE "dispatch"
          /\ UNCHANGED <<checked, supported, denied, execute>>

Early == /\ Bug = "early"
         /\ ~checked
         /\ plan' = "dispatch"
         /\ supported' = TRUE
         /\ execute' = TRUE
         /\ UNCHANGED <<checked, denied>>

Reset == /\ plan # "pending"
         /\ checked' = FALSE
         /\ supported' = FALSE
         /\ denied' = FALSE
         /\ execute' = FALSE
         /\ plan' = "pending"

Next == Preflight \/ Decide \/ Early \/ Reset
Spec == Init /\ [][Next]_vars

TypeOK == /\ <<checked, supported, denied, execute>> \in BOOLEAN \X BOOLEAN \X BOOLEAN \X BOOLEAN
          /\ plan \in {"pending", "inspect", "deny", "reject", "dispatch"}

Answered == checked /\ plan # "pending"
InspectOnly == Answered /\ ~execute => plan = "inspect"
DenialWins == Answered /\ execute /\ denied => plan = "deny"
RejectUnsupported == Answered /\ execute /\ ~denied /\ ~supported => plan = "reject"
DispatchGate == (plan = "dispatch") <=> (Answered /\ execute /\ supported /\ ~denied)

WitnessDispatch == plan # "dispatch"
WitnessMixed == ~(plan = "deny" /\ ~supported)
=============================================================================
