------------------------------- MODULE Network --------------------------------
EXTENDS Naturals
CONSTANT Bug

\* Two independent owners share a durable hop key. A and B stand for distinct requests.
Owners == 1..2
VARIABLES request, saved, pc, sends, prior, action, crashed
vars == <<request, saved, pc, sends, prior, action, crashed>>
Init ==
    /\ request = "" /\ saved = FALSE /\ sends = 0
    /\ pc = [i \in Owners |-> "idle"]
    /\ prior = "" /\ action = "" /\ crashed = FALSE

Lookup(r) == CASE request = "" -> "fresh"
               [] request # "" /\ request # r -> "conflict"
               [] request = r /\ saved -> "saved"
               [] request = r /\ ~saved -> "uncertain"

Decide(c) == CASE c = "fresh" -> IF Bug = "drop" THEN "uncertain" ELSE "dispatch"
               [] c = "saved" -> IF Bug = "replay" THEN "dispatch" ELSE "deliver"
               [] c = "uncertain" -> IF Bug = "retry" THEN "dispatch" ELSE "uncertain"
               [] c = "conflict" -> IF Bug = "alias" THEN "deliver" ELSE "conflict"

\* Recovery and a competing caller both start at Claim, never at Dispatch.
Claim(i, r) ==
    /\ pc[i] = "idle"
    /\ prior' = Lookup(r) /\ action' = Decide(prior')
    /\ request' = IF request = "" /\ Bug # "split" THEN r ELSE request
    /\ pc' = [pc EXCEPT ![i] = IF action' = "dispatch" THEN "ready" ELSE "idle"]
    /\ UNCHANGED <<saved, sends, crashed>>

Dispatch(i) ==
    /\ pc[i] = "ready" /\ sends < 2
    /\ sends' = sends + 1
    /\ pc' = [pc EXCEPT ![i] = "sent"]
    /\ UNCHANGED <<request, saved, prior, action, crashed>>

Save(i) ==
    /\ pc[i] = "sent" /\ saved' = TRUE
    /\ pc' = [pc EXCEPT ![i] = "idle"]
    /\ UNCHANGED <<request, sends, prior, action, crashed>>

Crash(i) ==
    /\ pc[i] # "idle" /\ crashed' = TRUE
    /\ pc' = [pc EXCEPT ![i] = "idle"]
    /\ prior' = "" /\ action' = ""
    /\ UNCHANGED <<request, saved, sends>>

Next == \E i \in Owners :
    (\E r \in {"A", "B"} : Claim(i, r)) \/ Dispatch(i) \/ Save(i) \/ Crash(i)
Spec == Init /\ [][Next]_vars

Once == sends <= 1
FreshOnly == (action = "dispatch") <=> (prior = "fresh")
Replay == (action = "deliver") <=> (prior = "saved")
Unresolved == prior = "uncertain" => action = "uncertain"
Mismatch == prior = "conflict" => action = "conflict"
NoRecovery == ~(crashed /\ sends = 1 /\ action = "uncertain")
NoDelivery == action # "deliver"
NoRace == ~(pc[1] = "ready" /\ action = "uncertain")
===============================================================================
