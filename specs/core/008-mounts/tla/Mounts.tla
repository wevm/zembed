------------------------------ MODULE Mounts ------------------------------
EXTENDS Naturals
\* One request observes all six inputs together. The host supplies the next
\* observation independently, including after an interrupted operation.
\* The overlay of a read-only backend holds one directory d and its child d/c.
\* The host may change the backend at any time between lookups.
CONSTANT Bug
VARIABLES binding, epoch, exact, record, revision, append, result
VARIABLES lowerDir, lowerChild, upperDir, upperChild, seen, asked
journal == <<binding, epoch, exact, record, revision, append, result>>
overlay == <<lowerDir, lowerChild, upperDir, upperChild, seen, asked>>
vars == <<journal, overlay>>
Records == {"vacant", "intent", "saved"}
Init ==
    /\ binding = FALSE /\ epoch = FALSE /\ exact = FALSE
    /\ record = "vacant" /\ revision = FALSE /\ append = FALSE
    /\ result = "idle"
    /\ lowerDir = FALSE /\ lowerChild = FALSE /\ upperDir = "none"
    /\ upperChild = FALSE /\ seen = "idle" /\ asked = FALSE

Decision(b, e, x, r, v, a) ==
    IF ~b /\ Bug # "skip_binding" THEN "reject_binding"
    ELSE IF ~e /\ Bug # "skip_epoch" THEN "fenced"
    ELSE IF r # "vacant" /\ ~x /\ Bug # "alias" THEN "conflict"
    ELSE IF r = "intent" THEN IF Bug = "repeat" THEN "commit" ELSE "uncertain"
    ELSE IF r = "saved" THEN IF Bug = "forget" THEN "commit" ELSE "replay"
    ELSE IF v THEN IF Bug = "stall" THEN "retry" ELSE "commit"
    ELSE IF a THEN IF Bug = "drop_append" THEN "conflict" ELSE "retry"
    ELSE IF Bug = "overwrite" THEN "commit" ELSE "conflict"

Request ==
    /\ result = "idle"
    /\ binding' \in BOOLEAN
    /\ epoch' \in BOOLEAN
    /\ exact' \in BOOLEAN
    /\ record' \in Records
    /\ revision' \in BOOLEAN
    /\ append' \in BOOLEAN
    /\ result' = Decision(binding', epoch', exact', record', revision', append')
    /\ UNCHANGED overlay
Reset ==
    /\ result # "idle"
    /\ binding' = FALSE /\ epoch' = FALSE /\ exact' = FALSE
    /\ record' = "vacant" /\ revision' = FALSE /\ append' = FALSE
    /\ result' = "idle"
    /\ UNCHANGED overlay
Spec == Init /\ [][Request \/ Reset]_vars

\* A backend change, or a private edit. Each forgets the last lookup.
Forget == seen' = "idle" /\ asked' = FALSE
Grow ==
    \/ lowerDir' = TRUE /\ UNCHANGED <<lowerChild, upperDir, upperChild>>
    \/ lowerDir /\ lowerChild' = TRUE /\ UNCHANGED <<lowerDir, upperDir, upperChild>>
Shrink ==
    /\ lowerDir' = FALSE /\ lowerChild' = FALSE /\ UNCHANGED <<upperDir, upperChild>>
\* mkdir d where the view lacks d makes an opaque directory. A copy-up of the
\* backend's d, as a write below it needs, makes a plain one.
Make ==
    /\ upperDir = "none" /\ ~lowerDir
    /\ upperDir' = "opaque" /\ UNCHANGED <<lowerDir, lowerChild, upperChild>>
CopyUp ==
    /\ upperDir = "none" /\ lowerDir
    /\ upperDir' = "plain" /\ UNCHANGED <<lowerDir, lowerChild, upperChild>>
Write ==
    /\ upperDir # "none"
    /\ upperChild' = TRUE /\ UNCHANGED <<lowerDir, lowerChild, upperDir>>
Edit == (Grow \/ Shrink \/ Make \/ CopyUp \/ Write) /\ Forget /\ UNCHANGED journal
\* A lookup of d/c: the private entry, else nothing below an opaque directory,
\* else whatever the backend holds now.
Reaches == ~upperChild /\ (upperDir # "opaque" \/ Bug = "reach")
Lookup ==
    /\ asked' = Reaches
    /\ seen' = IF upperChild THEN "private"
               ELSE IF Reaches /\ lowerChild THEN "lower" ELSE "absent"
    /\ UNCHANGED <<lowerDir, lowerChild, upperDir, upperChild>>
    /\ UNCHANGED journal
OverlaySpec == Init /\ [][Edit \/ Lookup]_vars

TypeOK ==
    /\ <<binding, epoch, exact, revision, append>> \in [1..5 -> BOOLEAN]
    /\ record \in Records
    /\ result \in {"idle", "reject_binding", "fenced", "conflict", "uncertain",
                   "replay", "retry", "commit"}
    /\ <<lowerDir, lowerChild, upperChild, asked>> \in [1..4 -> BOOLEAN]
    /\ upperDir \in {"none", "opaque", "plain"}
    /\ seen \in {"idle", "private", "lower", "absent"}

Current == binding /\ epoch
Fresh == Current /\ record = "vacant"
BindingFirst == ~binding /\ result # "idle" => result = "reject_binding"
EpochFirst == binding /\ ~epoch => result = "fenced"
ExactOnly == Current /\ record # "vacant" /\ ~exact => result = "conflict"
NoRepeat == Current /\ exact /\ record = "intent" => result = "uncertain"
SavedWins == Current /\ exact /\ record = "saved" => result = "replay"
AppendRetries == Fresh /\ ~revision /\ append => result = "retry"
ReplacementConflicts == Fresh /\ ~revision /\ ~append => result = "conflict"
FreshCommits == Fresh /\ revision => result = "commit"
\* An opaque directory never asks the backend, and a plain one still shows it.
OpaqueHides ==
    /\ upperDir = "opaque" => ~asked /\ seen # "lower"
    /\ upperDir # "opaque" /\ ~upperChild /\ lowerChild /\ seen # "idle" => seen = "lower"

WitnessReplay == ~(result = "replay" /\ ~revision)
WitnessHidden == ~(upperDir = "opaque" /\ lowerChild /\ seen = "absent")
=============================================================================
