----------------------------- MODULE Python -----------------------------
EXTENDS Naturals
CONSTANTS N, Bug
VARIABLES id, pending, prior, waiting, op, reply, result
vars == <<id, pending, prior, waiting, op, reply, result>>

Init == /\ id = 0 /\ pending = FALSE
        /\ prior = 0 /\ waiting = FALSE
        /\ op = "init" /\ reply = 0 /\ result = "init"

Record(kind, arg) == /\ prior' = id /\ waiting' = pending
                     /\ op' = kind /\ reply' = arg

Issue ==
    /\ Record("issue", 0)
    /\ IF pending /\ Bug # "overwrite" THEN
           /\ result' = "Busy" /\ UNCHANGED <<id, pending>>
       ELSE IF id = N /\ Bug # "wrap" THEN
           /\ result' = "LimitExceeded" /\ UNCHANGED <<id, pending>>
       ELSE
           /\ result' = "issued" /\ id' = (id + 1) % (N + 1) /\ pending' = TRUE

Accept ==
    \E arg \in 0..N :
        /\ Record("accept", arg)
        /\ id' = id
        /\ IF (pending \/ Bug = "duplicate") /\ (arg = id \/ Bug = "wrong") THEN
               /\ result' = "accepted" /\ pending' = FALSE
           ELSE
               /\ result' = "Stale" /\ pending' = pending

Spec == Init /\ [][Issue \/ Accept]_vars

TypeOK == id \in 0..N /\ pending \in BOOLEAN /\ (pending => id # 0)
Preserved == id = prior /\ pending = waiting
Exclusive == op = "issue" /\ waiting => result = "Busy" /\ Preserved
Fresh == op = "issue" /\ ~waiting =>
    IF prior = N THEN result = "LimitExceeded" /\ Preserved
    ELSE result = "issued" /\ pending /\ id = prior + 1
Matches == op = "accept" /\ waiting =>
    IF reply = prior THEN result = "accepted" /\ ~pending /\ id = prior
    ELSE result = "Stale" /\ Preserved
Once == op = "accept" /\ ~waiting => result = "Stale" /\ Preserved
WitnessLimit == result # "LimitExceeded"
=============================================================================
