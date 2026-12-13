-------------------------------- MODULE Kernel --------------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug

Rights == {"read", "run"}
Absent == {"omitted"}
Select(parent, child) ==
    IF child = Absent \/ (Bug = "empty" /\ child = {}) THEN parent
    ELSE IF child \subseteq parent THEN child ELSE {"denied"}

\* A reader awaits a provider. Its slot can turn over once before a reply arrives.
VARIABLES generation, reply, sent, pipe, out, writer, reader, cancelled, checked
ticket == <<generation, reply>>
data == <<sent, pipe, out>>
ends == <<writer, reader>>
vars == <<ticket, data, ends, cancelled, checked>>
Init ==
    /\ checked = (\A p \in SUBSET Rights, c \in (SUBSET Rights) \cup {Absent} :
         LET result == Select(p, c) IN
         IF c = Absent THEN result = p ELSE IF c \ p # {} THEN result = {"denied"}
         ELSE \A r \in Rights : (r \in result) <=> (r \in c))
    /\ generation = 1 /\ reply = 0 /\ cancelled = FALSE
    /\ sent = 0 /\ pipe = <<>> /\ out = <<>>
    /\ writer = "open" /\ reader = "wait"

Reuse ==
    /\ reader = "wait" /\ generation = 1 /\ generation' = 2
    /\ UNCHANGED <<reply, data, ends>>
Answer ==
    /\ reader = "wait" /\ reply' \in 1..generation
    /\ reply' = generation \/ Bug = "late"
    /\ reader' = "open" /\ UNCHANGED <<generation, data, writer>>
Send ==
    /\ writer = "open" /\ reader # "closed"
    /\ pipe = <<>> \/ Bug = "overwrite"
    /\ sent' = sent + 1 /\ pipe' = <<sent'>>
    /\ writer' = IF sent' = 2 THEN "done" ELSE "open"
    /\ UNCHANGED <<ticket, out, reader>>
Read ==
    /\ reader = "open" /\ pipe # <<>>
    /\ out' = Append(out, Head(pipe)) /\ pipe' = Tail(pipe)
    /\ UNCHANGED <<ticket, sent, ends>>
End ==
    /\ reader = "open" /\ writer = "done" /\ (pipe = <<>> \/ Bug = "eof")
    /\ reader' = "eof" /\ UNCHANGED <<ticket, data, writer>>
Close ==
    /\ reader = "open" /\ reader' = "closed" /\ UNCHANGED <<ticket, data, writer>>
Broken ==
    /\ writer = "open" /\ reader = "closed" /\ Bug # "wake"
    /\ writer' = "epipe" /\ UNCHANGED <<ticket, data, reader>>

Finished == writer # "open" /\ reader \notin {"open", "wait"}
Drive ==
    /\ ~cancelled /\ (Reuse \/ Answer \/ Send \/ Read \/ End \/ Close \/ Broken)
    /\ UNCHANGED <<cancelled, checked>>
Cancel ==
    /\ ~Finished /\ ~cancelled /\ cancelled' = TRUE
    /\ reader' = "closed" /\ writer' = IF Bug = "orphan" THEN writer ELSE "stopped"
    /\ UNCHANGED <<ticket, data, checked>>
Next == Drive \/ Cancel \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(Drive)

Policy == checked
Correlated == reply = 0 \/ reply = generation
Fifo == out \o pipe = SubSeq(<<1, 2>>, 1, sent) /\ Len(pipe) <= 1
Drained == reader = "eof" => out = <<1, 2>>
Stopped == cancelled => Finished
Settles == <>Finished
NoDrain == ~(reader = "eof" /\ generation = 2)
NoBroken == ~(writer = "epipe" /\ pipe = <<1>>)
=============================================================================
