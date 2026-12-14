----------------------------- MODULE Cursor -----------------------------
EXTENDS Naturals, Sequences
CONSTANTS Size, Capacity, Bug
VARIABLES sent, due, pipe, output, phase, cut
vars == <<sent, due, pipe, output, phase, cut>>

Init == /\ sent = 0 /\ due = 0
        /\ pipe = <<>> /\ output = <<>>
        /\ phase = "live" /\ cut = FALSE

Accept == /\ phase # "down" /\ due = 0
          /\ \E n \in 1..(Size - sent):
               /\ Len(pipe) + n <= Capacity
               /\ pipe' = pipe \o [i \in 1..n |-> sent + i]
               /\ due' = n
          /\ UNCHANGED <<sent, output, phase, cut>>

Drain == /\ phase # "down" /\ pipe # <<>>
         /\ output' = Append(output, Head(pipe))
         /\ pipe' = Tail(pipe)
         /\ UNCHANGED <<sent, due, phase, cut>>

Valid(s, n) == /\ s <= Size /\ n > 0
               /\ IF Bug = "strict" THEN n < Size - s ELSE n <= Size - s

Ack == /\ phase # "down" /\ Valid(sent, due)
       /\ sent' = CASE Bug = "whole" -> Size
                     [] Bug = "restart" -> due
                     [] OTHER -> sent + due
       /\ due' = 0
       /\ UNCHANGED <<pipe, output, phase, cut>>

Crash == /\ phase = "live"
         /\ phase' = "down"
         /\ cut' = (output = <<1>> /\ pipe = <<>> /\ due = 1 /\ sent = 0)
         /\ UNCHANGED <<sent, due, pipe, output>>

Resume == /\ phase = "down"
          /\ phase' = "resumed"
          /\ UNCHANGED <<sent, due, pipe, output, cut>>

Rest == /\ phase # "down" /\ sent = Size /\ pipe = <<>> /\ UNCHANGED vars
Next == Resume \/ Crash \/ Accept \/ Drain \/ Ack \/ Rest
Spec == Init /\ [][Next]_vars

TypeOK == /\ sent \in 0..Size /\ due \in 0..Capacity
          /\ Len(pipe) <= Capacity /\ Len(output) <= Size
          /\ phase \in {"live", "down", "resumed"} /\ cut \in BOOLEAN
NoSkip == sent + due <= Len(output) + Len(pipe)
NoRepeat == /\ sent + due >= Len(output) + Len(pipe)
            /\ output \o pipe = [i \in 1..(Len(output) + Len(pipe)) |-> i]
ValidCounts == \A n \in (0..Capacity) \cup {Size + 1}:
                 Valid(sent, n) = (n > 0 /\ sent + n <= Size)
WitnessContinuation == ~(cut /\ phase = "resumed" /\ sent = Size /\ Len(output) = Size)
=========================================================================
