------------------------------ MODULE Mounts ------------------------------
EXTENDS Naturals
\* One request observes all seven inputs together. The host supplies the next
\* observation independently, including after an interrupted operation.
CONSTANT Bug
VARIABLES binding, epoch, exact, record, revision, op, present, result
vars == <<binding, epoch, exact, record, revision, op, present, result>>
Records == {"vacant", "intent", "saved"}
Ops == {"append", "replace", "create"}
Init ==
    /\ binding = FALSE /\ epoch = FALSE /\ exact = FALSE
    /\ record = "vacant" /\ revision = FALSE /\ op = "replace" /\ present = FALSE
    /\ result = "idle"

Decision(b, e, x, r, v, o, p) ==
    IF ~b /\ Bug # "skip_binding" THEN "reject_binding"
    ELSE IF ~e /\ Bug # "skip_epoch" THEN "fenced"
    ELSE IF r # "vacant" /\ ~x /\ Bug # "alias" THEN "conflict"
    ELSE IF r = "intent" THEN IF Bug = "repeat" THEN "commit" ELSE "uncertain"
    ELSE IF r = "saved" THEN IF Bug = "forget" THEN "commit" ELSE "replay"
    ELSE IF o = "create" /\ p /\ Bug # "clobber" THEN "conflict"
    ELSE IF v THEN IF Bug = "stall" THEN "retry" ELSE "commit"
    ELSE IF o = "append" THEN IF Bug = "drop_append" THEN "conflict" ELSE "retry"
    ELSE IF Bug = "overwrite" THEN "commit" ELSE "conflict"

Request ==
    /\ result = "idle"
    /\ binding' \in BOOLEAN
    /\ epoch' \in BOOLEAN
    /\ exact' \in BOOLEAN
    /\ record' \in Records
    /\ revision' \in BOOLEAN
    /\ op' \in Ops
    /\ present' \in BOOLEAN
    /\ result' = Decision(binding', epoch', exact', record', revision', op', present')
Reset ==
    /\ result # "idle"
    /\ binding' = FALSE /\ epoch' = FALSE /\ exact' = FALSE
    /\ record' = "vacant" /\ revision' = FALSE /\ op' = "replace" /\ present' = FALSE
    /\ result' = "idle"
Spec == Init /\ [][Request \/ Reset]_vars

TypeOK ==
    /\ <<binding, epoch, exact, revision, present>> \in [1..5 -> BOOLEAN]
    /\ op \in Ops
    /\ record \in Records
    /\ result \in {"idle", "reject_binding", "fenced", "conflict", "uncertain",
                   "replay", "retry", "commit"}

Current == binding /\ epoch
Fresh == Current /\ record = "vacant"
BindingFirst == ~binding /\ result # "idle" => result = "reject_binding"
EpochFirst == binding /\ ~epoch => result = "fenced"
ExactOnly == Current /\ record # "vacant" /\ ~exact => result = "conflict"
NoRepeat == Current /\ exact /\ record = "intent" => result = "uncertain"
SavedWins == Current /\ exact /\ record = "saved" => result = "replay"
AppendRetries == Fresh /\ ~revision /\ op = "append" => result = "retry"
ReplacementConflicts == Fresh /\ ~revision /\ op = "replace" => result = "conflict"
FreshCommits == Fresh /\ revision /\ op # "create" => result = "commit"
CreateExclusive == Fresh /\ op = "create" =>
    result = (IF present \/ ~revision THEN "conflict" ELSE "commit")

WitnessReplay == ~(result = "replay" /\ ~revision)
=============================================================================
