------------------------------- MODULE Sandbox -------------------------------
EXTENDS Naturals
CONSTANT Bug

Tools == {"inspect", "publish"}
FS == {"read", "write"}
Resources == FS \cup {"clock", "random"}
Libs == {"esnext", "web", "node"}
Caps == 0..2
Absent == {"absent"}
Options(domain) == (SUBSET domain) \cup {Absent}

Select(base, run) ==
    IF base = Absent THEN IF run = Absent THEN {} ELSE run
    ELSE IF run = Absent THEN base ELSE base \cap run

Resolve(t, s, u, v) ==
    Select(t, u) \cup Select(s, v) \cup
        (IF Bug = "couple" /\ Select(t, u) # {} THEN FS ELSE {})

\* Check membership independently of the set construction, including empty maps.
Allows(base, run, op) ==
    /\ base # Absent \/ run # Absent
    /\ base = Absent \/ op \in base
    /\ run = Absent \/ op \in run

AllOptions ==
    \A t, u \in Options(Tools), s, v \in Options(Resources) :
        LET rights == Resolve(t, s, u, v) IN
        /\ \A op \in Tools : (op \in rights) <=> Allows(t, u, op)
        /\ \A op \in Resources : (op \in rights) <=> Allows(s, v, op)

MinCap(a, b) == IF a < b THEN a ELSE b
Meet(a, b) == IF a = 0 THEN b ELSE IF b = 0 THEN a ELSE MinCap(a, b)
Open(cap, used) == cap = 0 \/ used < cap

\* Project onto one operation, one durable call ID and one snapshot per trace.
VARIABLES lib, op, inside, saved, cap, phase, current, limit, match, granted,
          ceiling, used, charged, work, count, recorded, answer, optionsOK
identity == <<lib, op, inside, saved, cap, optionsOK>>
policy == <<phase, current, limit, match, granted, ceiling>>
ledger == <<work, count, recorded, answer>>
vars == <<identity, policy, used, charged, ledger>>

Init ==
    /\ optionsOK = AllOptions
    /\ lib \in Libs
    /\ op \in Tools \cup Resources
    /\ inside \in (IF op \in FS THEN BOOLEAN ELSE {TRUE})
    /\ saved \in BOOLEAN
    /\ cap \in Caps
    /\ phase = "live"
    /\ current = saved /\ granted = saved
    /\ limit = cap /\ ceiling = cap
    /\ match = "yes"
    /\ used = 0 /\ charged = 0
    /\ work = "new" /\ count = 0 /\ recorded = 0 /\ answer = 0

Charge ==
    /\ Open(ceiling, used) /\ charged < 3
    /\ used' = used + 1 /\ charged' = charged + 1
    /\ UNCHANGED <<identity, policy, ledger>>

Dispatch ==
    /\ work = "new" /\ granted /\ (inside \/ Bug = "outside")
    /\ count' = count + 1 /\ work' = "sent"
    /\ UNCHANGED <<identity, policy, used, charged, recorded, answer>>

Commit ==
    /\ work = "sent"
    /\ recorded' \in {1, 2} /\ answer' = recorded' /\ work' = "done"
    /\ UNCHANGED <<identity, policy, used, charged, count>>

Freeze ==
    /\ phase = "live" /\ phase' = "frozen"
    /\ UNCHANGED <<identity, current, limit, match, granted, ceiling, used, charged, ledger>>

Restore ==
    /\ phase = "frozen"
    /\ match' \in {"yes", "tenant", "image", "lib"}
    /\ current' \in BOOLEAN /\ limit' \in Caps
    /\ IF match' = "yes" \/ Bug = "mismatch" THEN
           /\ phase' = "resumed"
           /\ granted' = (IF Bug = "widen" THEN current' ELSE saved /\ current')
           /\ ceiling' = Meet(cap, limit')
           /\ used' = (IF Bug = "reset" THEN 0 ELSE used)
           /\ work' = (IF work # "sent" THEN work
                        ELSE IF Bug = "repeat" THEN "new" ELSE "uncertain")
           /\ answer' = (IF Bug = "resample" /\ recorded # 0 THEN 3 - recorded ELSE recorded)
       ELSE
           /\ phase' = "refused" /\ granted' = FALSE
           /\ UNCHANGED <<ceiling, used, work, answer>>
    /\ UNCHANGED <<identity, charged, count, recorded>>

Next == Freeze \/ Restore \/
        (phase \in {"live", "resumed"} /\ (Charge \/ Dispatch \/ Commit)) \/
        UNCHANGED vars
Spec == Init /\ [][Next]_vars

Policy == optionsOK
Identity == (phase = "refused") <=> (match # "yes")
Authority == granted = (phase # "refused" /\ saved /\ current)
Scope == count = 0 \/ (inside /\ saved)
Budget ==
    /\ used = charged
    /\ phase # "refused" => (Open(ceiling, used) = (Open(cap, charged) /\ Open(limit, charged)))
AtMostOnce == count <= 1
Replay == answer = recorded
NoResume == ~(phase = "resumed" /\ work = "uncertain" /\ charged = 3)
=============================================================================
