-------------------------------- MODULE Volume --------------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug

\* One authorized request and one peer append. The second file exposes partial patches.
VARIABLES op, phase, peer, rev, bytes, other, lookup, held, tag, retried,
          calls, outcome, recorded, delivered, before, atRev
tree == <<rev, bytes, other>>
read == <<lookup, held, tag, retried>>
ledger == <<calls, outcome, recorded, delivered>>
audit == <<before, atRev>>
vars == <<op, phase, peer, tree, read, ledger, audit>>
A == <<"A">>
\* The caller prepares its edit or patch before the worker looks up any blobs.
Expected == 1
Edit(v) == <<"X">> \o Tail(v)
Init ==
    /\ op \in {"edit", "append", "patch"} /\ phase = "intent"
    /\ peer = FALSE /\ rev = Expected /\ bytes = A /\ other = 0
    /\ lookup = 0 /\ held = <<>> /\ tag = 0 /\ retried = ""
    /\ calls = 0 /\ outcome = "" /\ recorded = "" /\ delivered = ""
    /\ before = <<>> /\ atRev = 0

Dispatch ==
    /\ phase = "intent" /\ phase' = "start" /\ calls' = calls + 1
    /\ UNCHANGED <<op, peer, tree, read, outcome, recorded, delivered, audit>>
Peer ==
    /\ ~peer /\ peer' = TRUE /\ bytes' = Append(bytes, "B") /\ rev' = rev + 1
    /\ UNCHANGED <<op, phase, other, read, ledger, audit>>
Lookup ==
    /\ phase = "start" /\ phase' = "fetch" /\ lookup' = rev /\ held' = bytes
    /\ UNCHANGED <<op, peer, tree, tag, retried, ledger, audit>>
Fetch ==
    /\ phase = "fetch" /\ phase' = "ready"
    /\ tag' = IF Bug = "retag" THEN rev ELSE lookup
    /\ UNCHANGED <<op, peer, tree, lookup, held, retried, ledger, audit>>
\* A missing blob invalidates the whole read. A refusal retries only a suffix.
Reload ==
    /\ lookup # rev
    /\ phase = "fetch" \/ (phase = "ready" /\ op = "append" /\ Bug # "replace")
    /\ phase' = "start" /\ retried' = phase
    /\ lookup' = 0 /\ held' = <<>> /\ tag' = 0
    /\ UNCHANGED <<op, peer, tree, ledger, audit>>
Commit ==
    /\ phase = "ready" /\ phase' = "applied"
    /\ atRev' = rev /\ before' = bytes
    /\ IF op = "append" THEN
           /\ tag = rev \/ Bug = "replace"
           /\ bytes' = Append(held, "C") /\ other' = other
           /\ rev' = rev + 1 /\ outcome' = "committed"
       ELSE IF tag = rev /\ (Expected = rev \/ Bug = "rebase") THEN
           /\ bytes' = Edit(held) /\ rev' = rev + 1 /\ outcome' = "committed"
           /\ other' = IF op = "patch" /\ Bug # "prefix" THEN 1 ELSE other
       ELSE /\ UNCHANGED tree /\ outcome' = "conflict"
    /\ UNCHANGED <<op, peer, read, calls, recorded, delivered>>
Record ==
    /\ phase = "applied" /\ phase' = "saved" /\ recorded' = outcome
    /\ UNCHANGED <<op, peer, tree, read, calls, outcome, delivered, audit>>
Finish ==
    /\ phase # "done"
    /\ IF recorded = "" /\ Bug = "retry" /\ calls = 1 THEN
           /\ phase' = "intent" /\ delivered' = ""
       ELSE /\ phase' = "done"
            /\ delivered' = IF recorded # "" THEN recorded
                            ELSE IF Bug = "guess" THEN "conflict" ELSE "uncertain"
    /\ UNCHANGED <<op, peer, tree, read, calls, outcome, recorded, audit>>
Next == Peer \/ Dispatch \/ Lookup \/ Fetch \/ Reload \/ Commit \/ Record \/ Finish
        \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars

Paired == tag = 0 \/ tag = lookup
Guarded == (op # "append" /\ outcome # "") =>
    ((outcome = "committed") <=> (atRev = Expected))
Suffix == (op = "append" /\ outcome = "committed") =>
    bytes = Append(before, "C") \o (IF rev > atRev + 1 THEN <<"B">> ELSE <<>>)
Atomic == op = "patch" => (other = 1 <=> Head(bytes) = "X")
Once == calls <= 1
Receipt == phase = "done" => delivered = (IF recorded = "" THEN "uncertain" ELSE outcome)
NoRetry == ~(retried = "ready" /\ bytes = <<"A", "B", "C">> /\ delivered = "committed")
NoConflict == ~(op = "edit" /\ delivered = "conflict" /\ bytes = <<"A", "B">>)
NoReload == ~(retried = "fetch" /\ tag = 2 /\ ~NoConflict)
NoFresh == ~(op = "edit" /\ delivered = "committed" /\ bytes = <<"X">>)
NoLoss == ~(op = "append" /\ outcome = "committed" /\ delivered = "uncertain")
=============================================================================
