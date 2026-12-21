-------------------------------- MODULE Budget --------------------------------
\* One budget across a call tree. A run lends half the fuel it holds to each
\* nested run, a JavaScript cell, a shell script or a Python script alike, and
\* each nested run sits one level below its caller. A nested run that ends
\* repays what it did not spend. Every unit of fuel spent anywhere in the tree
\* comes out of the root's grant.
EXTENDS Naturals, FiniteSets
CONSTANTS Fuel, MaxDepth, MaxNodes, Bug

Nodes == 1..MaxNodes

\* live: the runs still going. used: every run started so far. parent: each
\* run's caller. level: how far below the root a run sits. counter: the level
\* the depth bound reads. held: the fuel a run holds now. loan: the fuel it
\* borrowed. spent: the fuel spent across the tree.
VARIABLES live, used, parent, level, counter, held, loan, spent
vars == <<live, used, parent, level, counter, held, loan, spent>>

Init ==
    /\ live = {1} /\ used = {1}
    /\ parent = [n \in Nodes |-> 0]
    /\ level = [n \in Nodes |-> 0] /\ counter = [n \in Nodes |-> 0]
    /\ held = [n \in Nodes |-> IF n = 1 THEN Fuel ELSE 0]
    /\ loan = [n \in Nodes |-> IF n = 1 THEN Fuel ELSE 0]
    /\ spent = 0

\* A run starts a nested run below it. "reset" gives the child a fresh grant
\* that its caller never pays. "hop" leaves a script's level out of the bound.
Lend(p, c) ==
    /\ p \in live /\ c \notin used
    /\ counter[p] < MaxDepth
    /\ LET amount == IF Bug = "reset" THEN Fuel ELSE held[p] \div 2
           paid == IF Bug = "reset" THEN 0 ELSE amount
       IN /\ amount > 0
          /\ held' = [held EXCEPT ![p] = @ - paid, ![c] = amount]
          /\ loan' = [loan EXCEPT ![c] = amount]
    /\ live' = live \cup {c} /\ used' = used \cup {c}
    /\ parent' = [parent EXCEPT ![c] = p]
    /\ level' = [level EXCEPT ![c] = level[p] + 1]
    /\ counter' = [counter EXCEPT ![c] = IF Bug = "hop" THEN counter[p] ELSE counter[p] + 1]
    /\ UNCHANGED spent

\* A run spends one unit of the fuel it holds.
Spend(n) ==
    /\ n \in live /\ held[n] > 0
    /\ held' = [held EXCEPT ![n] = @ - 1]
    /\ spent' = spent + 1
    /\ UNCHANGED <<live, used, parent, level, counter, loan>>

\* A nested run with no live child ends and repays what it holds. "overspend"
\* repays the whole loan, as if the run had spent nothing.
Finish(c) ==
    /\ c \in live /\ c # 1
    /\ \A n \in live : parent[n] # c
    /\ LET back == IF Bug = "overspend" THEN loan[c] ELSE held[c]
       IN held' = [held EXCEPT ![parent[c]] = @ + back, ![c] = 0]
    /\ live' = live \ {c}
    /\ UNCHANGED <<used, parent, level, counter, loan, spent>>

Next ==
    \/ \E p, c \in Nodes : Lend(p, c)
    \/ \E n \in Nodes : Spend(n) \/ Finish(n)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ live \subseteq Nodes /\ used \subseteq Nodes /\ live \subseteq used
    /\ parent \in [Nodes -> 0..MaxNodes]
    /\ level \in [Nodes -> Nat] /\ counter \in [Nodes -> Nat]
    /\ held \in [Nodes -> Nat] /\ loan \in [Nodes -> Nat] /\ spent \in Nat

\* B1: the tree spends at most the root's fuel.
Bounded == spent <= Fuel
\* B2: no run sits more than MaxDepth levels below the root.
Shallow == \A n \in live : level[n] <= MaxDepth

\* Witnesses: each must be violated, so TLC shows the state is reachable.
NoDeepRun == ~(\E n \in live : level[n] = MaxDepth)
NoSpentGrant == spent < Fuel
=============================================================================
