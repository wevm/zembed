-------------------------------- MODULE Store ---------------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug

\* Token zero denotes absence. P, Q and R represent three distinct byte strings.
\* History observes successful proposals independently of the two retained witnesses.
VARIABLES token, body, proofs, history, before, parent, proposal, result, issued
storage == <<token, body, proofs>>
vars == <<storage, history, before, parent, proposal, result, issued>>
Init ==
    /\ token = 0 /\ body = "" /\ proofs = [i \in 0..3 |-> ""] /\ history = <<>>
    /\ before = 0 /\ parent = 0 /\ proposal = "" /\ result = "" /\ issued = 0

Prior(k, v) ==
    IF proofs[k] = "" THEN IF Bug = "guess" THEN "conflict" ELSE "uncertain"
    ELSE IF (IF Bug = "latest" THEN body ELSE proofs[k]) = v THEN "replayed"
    ELSE "conflict"

\* A lost acknowledgment leaves the same storage. Any old input may arrive again.
Exchange(k, v) ==
    /\ before' = token /\ parent' = k /\ proposal' = v
    /\ history' = IF k = token THEN Append(history, v) ELSE history
    /\ IF k = token \/ Bug = "stale" THEN
           /\ token < 4 /\ token' = token + 1 /\ body' = v /\ result' = "stored"
           /\ proofs' = [i \in 0..3 |-> IF i = token /\ Bug # "split" THEN v
                         ELSE IF i + 2 <= token THEN "" ELSE proofs[i]]
       ELSE /\ UNCHANGED storage /\ result' = Prior(k, v)
    /\ issued' = IF result' = "stored" \/ (Bug = "grant" /\ result' = "replayed")
                 THEN token' ELSE 0
Next == \E k \in 0..3, v \in {"P", "Q", "R"} : k <= token /\ Exchange(k, v)
Spec == Init /\ [][Next]_vars

Serial == token = Len(history) /\ (token > 0 => body = history[token])
Paired == \A i \in 0..3 : proofs[i] =
    IF i < token /\ token <= i + 2 THEN history[i + 1] ELSE ""
Historical == (parent < before /\ before <= parent + 2) =>
    result = (IF history[parent + 1] = proposal THEN "replayed" ELSE "conflict")
Expired == before > parent + 2 => result = "uncertain"
FreshOnly == result # "" =>
    IF before = parent THEN issued = token /\ result = "stored" ELSE issued = 0
SameHead == parent = 1 /\ before = 3 /\ body = "R" /\ proposal = "P"
NoReplay == ~(SameHead /\ result = "replayed")
NoConflict == ~(SameHead /\ result = "conflict")
NoExpiry == ~(parent = 1 /\ before = 4 /\ result = "uncertain")
=============================================================================
