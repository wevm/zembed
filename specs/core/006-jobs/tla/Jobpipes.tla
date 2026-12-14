------------------------------ MODULE Jobpipes ------------------------------
EXTENDS Naturals, Sequences
CONSTANTS Capacity, Bug
VARIABLES cap, queue, readerClosed, writerClosed, before, op, input, size, status, output, count
vars == <<cap, queue, readerClosed, writerClosed, before, op, input, size, status, output, count>>
Bytes == {0, 255}
Offers == {<<>>} \cup [1..1 -> Bytes] \cup [1..2 -> Bytes]
Min(a,b) == IF a < b THEN a ELSE b

Init == /\ cap = Capacity /\ queue = <<>> /\ before = <<>>
        /\ readerClosed = FALSE /\ writerClosed = FALSE
        /\ op = "init" /\ input = <<>> /\ size = 0
        /\ status = "ok" /\ output = <<>> /\ count = 0

Write(data) ==
    LET n == Min(Len(data), cap - Len(queue))
        closed == writerClosed \/ (readerClosed /\ Bug # "ignore")
    IN /\ op' = "write" /\ input' = data /\ size' = 0 /\ output' = <<>>
       /\ status' = CASE data = <<>> -> "ok"
                         [] data # <<>> /\ closed -> "broken"
                         [] data # <<>> /\ ~closed /\ n = 0 /\ Bug # "full" -> "wait"
                         [] OTHER -> "ok"
       /\ count' = IF closed THEN 0 ELSE n
       /\ queue' = queue \o SubSeq(data, 1, count')
       /\ UNCHANGED <<readerClosed, writerClosed>>

Read(limit) ==
    LET n == Min(limit, Len(queue))
        stop == readerClosed \/ (writerClosed /\ Bug = "early")
    IN /\ op' = "read" /\ input' = <<>> /\ size' = limit
       /\ count' = IF stop THEN 0 ELSE n
       /\ status' = IF n = 0 /\ limit > 0 /\ ~readerClosed /\ ~writerClosed
                    THEN "wait" ELSE "ok"
       /\ output' = IF Bug = "corrupt" /\ count' > 0 THEN <<255>>
                    ELSE SubSeq(queue, 1, count')
       /\ queue' = SubSeq(queue, count' + 1, Len(queue))
       /\ UNCHANGED <<readerClosed, writerClosed>>

Close(end) == /\ op' = end /\ input' = <<>> /\ size' = 0
              /\ readerClosed' = (readerClosed \/ end = "reader")
              /\ writerClosed' = (writerClosed \/ end = "writer")
              /\ status' = "ok" /\ count' = 0 /\ output' = <<>>
              /\ UNCHANGED queue

Next == /\ before' = queue /\ UNCHANGED cap
        /\ \/ \E data \in Offers : Write(data)
           \/ \E limit \in 0..2 : Read(limit)
           \/ \E end \in {"reader", "writer"} : Close(end)
Spec == Init /\ [][Next]_vars

TypeOK == /\ Len(queue) <= cap /\ queue \in Seq(Bytes)
          /\ readerClosed \in BOOLEAN /\ writerClosed \in BOOLEAN
          /\ status \in {"wait", "broken", "ok"} /\ count \in 0..2
Prefix == op = "write" /\ ~readerClosed /\ ~writerClosed =>
          /\ queue = before \o SubSeq(input, 1, count)
          /\ count = Min(cap - Len(before), Len(input))
          /\ status = IF Len(before) = cap /\ input # <<>> THEN "wait" ELSE "ok"
Fifo == op = "read" => /\ before = output \o queue /\ Len(output) = count
Drain == op = "read" =>
         /\ count = IF readerClosed THEN 0 ELSE Min(size, Len(before))
         /\ status = IF size > 0 /\ ~readerClosed /\ before = <<>> /\ ~writerClosed
                     THEN "wait" ELSE "ok"
Broken == op = "write" /\ (readerClosed \/ writerClosed) =>
          /\ queue = before /\ count = 0
          /\ status = IF input = <<>> THEN "ok" ELSE "broken"

WitnessPartial == ~(op = "write" /\ count > 0 /\ count < Len(input))
WitnessDrain == ~(op = "read" /\ writerClosed /\ count > 0 /\ queue = <<>>)
=============================================================================
