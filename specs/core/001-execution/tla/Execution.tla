-------------------------------- MODULE Execution --------------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug

\* The same subset rule applies independently to programs, tools and resources.
Rights == {"read", "write"}
Absent == {"omitted"}
Select(parent, child) ==
    IF child = Absent \/ (Bug = "empty" /\ child = {}) THEN parent
    ELSE IF child \subseteq parent THEN child ELSE {"denied"}

\* A reader awaits a provider. Its slot can turn over once before a reply arrives.
VARIABLES generation, reply, sent, pipe, out, pending, writer, reader, cancelled, checked
ticket == <<generation, reply>>
data == <<sent, pipe, out, pending>>
ends == <<writer, reader>>
vars == <<ticket, data, ends, cancelled, checked>>
Input == <<1, 2>>
Init ==
    /\ checked = (\A p \in SUBSET Rights, c \in (SUBSET Rights) \cup {Absent} :
         LET result == Select(p, c) IN
         IF c = Absent THEN result = p ELSE IF c \ p # {} THEN result = {"denied"}
         ELSE \A r \in Rights : (r \in result) <=> (r \in c))
    /\ generation = 1 /\ reply = 0 /\ cancelled = FALSE
    /\ sent = 0 /\ pipe = <<>> /\ out = <<>> /\ pending = Input
    /\ writer = "open" /\ reader = "wait"

Reuse ==
    /\ reader = "wait" /\ generation = 1 /\ generation' = 2
    /\ UNCHANGED <<reply, data, ends>>
Answer ==
    /\ reader = "wait" /\ reply' \in 1..generation
    /\ reply' = generation \/ Bug = "late"
    /\ reader' = "open" /\ UNCHANGED <<generation, data, writer>>
\* The pipe accepts one byte. The reader may drain it before the writer sees the count.
Send ==
    /\ writer = "open" /\ reader # "closed"
    /\ pipe = <<>> \/ Bug = "overwrite"
    /\ sent' = sent + 1 /\ pipe' = <<Head(pending)>> /\ writer' = "ack"
    /\ UNCHANGED <<ticket, out, reader, pending>>
Ack ==
    /\ writer = "ack" /\ pending' = IF Bug = "short" THEN <<>> ELSE Tail(pending)
    /\ writer' = IF pending' = <<>> THEN "done" ELSE "open"
    /\ UNCHANGED <<ticket, sent, pipe, out, reader>>
Read ==
    /\ reader = "open" /\ pipe # <<>>
    /\ out' = Append(out, Head(pipe)) /\ pipe' = Tail(pipe)
    /\ UNCHANGED <<ticket, sent, ends, pending>>
End ==
    /\ reader = "open" /\ writer = "done" /\ (pipe = <<>> \/ Bug = "eof")
    /\ reader' = "eof" /\ UNCHANGED <<ticket, data, writer>>
Close ==
    /\ reader = "open" /\ reader' = "closed" /\ UNCHANGED <<ticket, data, writer>>
Broken ==
    /\ writer = "open" /\ reader = "closed" /\ Bug # "wake"
    /\ writer' = "epipe" /\ UNCHANGED <<ticket, data, reader>>

Finished == writer \notin {"open", "ack"} /\ reader \notin {"open", "wait"}
Drive ==
    /\ ~cancelled /\ (Reuse \/ Answer \/ Send \/ Ack \/ Read \/ End \/ Close \/ Broken)
    /\ UNCHANGED <<cancelled, checked>>
Cancel ==
    /\ ~Finished /\ ~cancelled /\ cancelled' = TRUE
    /\ reader' = "closed" /\ writer' = IF Bug = "orphan" THEN writer ELSE "stopped"
    /\ UNCHANGED <<ticket, data, checked>>
Next == Drive \/ Cancel \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars /\ WF_vars(Drive)

Policy == checked
Correlated == reply = 0 \/ reply = generation
Fifo == out \o pipe = SubSeq(Input, 1, sent) /\ Len(pipe) <= 1
Drained == reader = "eof" => out = Input
Stopped == cancelled => Finished
Settles == <>Finished
Suffix ==
    LET first == IF writer = "ack" THEN sent ELSE sent + 1
    IN ~cancelled => pending = SubSeq(Input, first, Len(Input))
NoDrain == ~(reader = "eof" /\ generation = 2)
NoBroken == ~(writer = "epipe" /\ pipe = <<1>>)
NoEarlyRead == ~(writer = "ack" /\ pending = Input /\ out = <<1>>)
=============================================================================
