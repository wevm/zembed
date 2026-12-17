------------------------------ MODULE Durability ------------------------------
\* One Brain step that hands an operation to a Hand and applies its edits. The
\* Brain's journal and the Hand's receipts survive a kill. Everything else the
\* Brain holds is lost, and recovery resumes from the journal.
EXTENDS Naturals
CONSTANTS MaxCrash, Bug

\* phase: the Brain's progress in memory. journal: the durable record, which
\* holds the checkpoint, the operation, the base and, once saved, the reply.
\* key: the operation ID the Brain sends. receipts: the IDs the Hand answered.
\* ran: Hand effects. ws: the Brain's files in memory. stored: the files the
\* store or the journaled checkpoint holds. edited: the Brain changed a file
\* after the base. acked: the step reported done. crashes: kills so far.
VARIABLES phase, journal, key, receipts, ran, ws, stored, edited, acked, crashes
vars == <<phase, journal, key, receipts, ran, ws, stored, edited, acked, crashes>>

\* A file set holds the Brain's edit, the Hand's two results, or half of them.
Files == SUBSET {"brain", "r1", "r2"}

Init ==
    /\ phase = "idle" /\ journal = "none" /\ key = 1 /\ receipts = {}
    /\ ran = 0 /\ ws = {} /\ stored = {} /\ edited = FALSE /\ acked = FALSE
    /\ crashes = 0

\* The Brain edits a file after the Hand's base, before its checkpoint.
Edit ==
    /\ phase = "idle" /\ ~edited
    /\ edited' = TRUE /\ ws' = ws \cup {"brain"}
    /\ UNCHANGED <<phase, journal, key, receipts, ran, stored, acked, crashes>>

\* The checkpoint, the operation and the base commit together.
Prepare ==
    /\ phase = "idle"
    /\ phase' = "ready" /\ journal' = "ready" /\ stored' = ws
    /\ UNCHANGED <<key, receipts, ran, ws, edited, acked, crashes>>

\* The Hand runs an operation once per ID and answers a repeat from its receipt.
Send ==
    /\ phase = "ready"
    /\ phase' = "sent"
    /\ ran' = IF key \in receipts THEN ran ELSE ran + 1
    /\ receipts' = receipts \cup {key}
    /\ UNCHANGED <<journal, key, ws, stored, edited, acked>>
    /\ UNCHANGED crashes

\* The reply commits to the journal before the Brain uses it.
Record ==
    /\ phase = "sent"
    /\ phase' = "replied" /\ journal' = "replied"
    /\ UNCHANGED <<key, receipts, ran, ws, stored, edited, acked, crashes>>

\* apply: every result or none, and the Brain's newer edit stays. A store
\* commits the new files in one swap.
Merge(f) == IF Bug = "blind" THEN {"r1", "r2"} ELSE f \cup {"r1", "r2"}
Apply ==
    /\ phase = "replied"
    /\ IF Bug = "split"
       THEN /\ phase' = "half" /\ ws' = ws \cup {"r1"} /\ stored' = ws \cup {"r1"}
       ELSE /\ phase' = "applied" /\ ws' = Merge(ws) /\ stored' = Merge(ws)
    /\ UNCHANGED <<journal, key, receipts, ran, edited, acked, crashes>>

\* The second edit of a split apply, as a store that swaps once per file does.
Finish ==
    /\ phase = "half"
    /\ phase' = "applied" /\ ws' = ws \cup {"r2"} /\ stored' = ws \cup {"r2"}
    /\ UNCHANGED <<journal, key, receipts, ran, edited, acked, crashes>>

\* The step ends in the journal, then the Brain reports it.
Commit ==
    /\ phase = "applied"
    /\ phase' = "done" /\ journal' = "done"
    /\ UNCHANGED <<key, receipts, ran, ws, stored, edited, acked, crashes>>

Ack ==
    /\ \/ phase = "done"
       \/ Bug = "early" /\ phase = "applied"
    /\ ~acked
    /\ acked' = TRUE
    /\ UNCHANGED <<phase, journal, key, receipts, ran, ws, stored, edited, crashes>>

\* A kill loses memory. Recovery resumes from the journal with the stored files.
\* A checkpoint keeps the run's name, so the operation keeps its ID.
Resume(j) ==
    CASE j = "none" -> "idle"
      [] j = "ready" -> "ready"
      [] j = "replied" -> "replied"
      [] j = "done" -> "done"
Crash ==
    /\ crashes < MaxCrash
    /\ crashes' = crashes + 1
    /\ phase' = Resume(journal)
    /\ ws' = IF journal = "none" THEN {} ELSE stored
    /\ edited' = (edited /\ journal # "none")
    /\ key' = IF Bug = "rekey" THEN key + 1 ELSE key
    /\ UNCHANGED <<journal, receipts, ran, stored, acked>>

Next == Edit \/ Prepare \/ Send \/ Record \/ Apply \/ Finish \/ Commit \/ Ack \/ Crash

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"idle", "ready", "sent", "replied", "half", "applied", "done"}
    /\ journal \in {"none", "ready", "replied", "done"}
    /\ key \in Nat /\ receipts \subseteq Nat /\ ran \in Nat
    /\ ws \in Files /\ stored \in Files
    /\ edited \in BOOLEAN /\ acked \in BOOLEAN /\ crashes \in Nat

\* D1: the Hand runs the operation at most once.
Once == ran <= 1
\* D2: a reported step is in the journal with its files.
Durable == acked => (journal = "done" /\ {"r1", "r2"} \subseteq stored)
\* D3: the stored files hold both results or neither.
Whole == ("r1" \in stored) = ("r2" \in stored)
\* D4: an apply keeps the Brain's edit made after the base.
Kept == (edited /\ phase \in {"applied", "done"}) => "brain" \in ws

\* Witnesses: each must be violated, so TLC shows the state is reachable.
NoRecoveredSend == ~(crashes > 0 /\ ran = 1 /\ receipts # {} /\ acked)
NoKeptEdit == ~(edited /\ acked /\ crashes > 0)
=============================================================================
