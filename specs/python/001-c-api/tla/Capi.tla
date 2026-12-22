-------------------------------- MODULE Capi ----------------------------------
\* Guest objects in a moving arena, their mirrors in a C heap that never moves,
\* and the instruction that calls a C function. A collection frees every object
\* that neither the guest nor a live mirror keeps, and moves every survivor to a
\* fresh cell. C reaches a guest object only through its mirror's handle, which
\* the collection rewrites. An instruction that calls C stores the result as a
\* pending result, so a rerun after a collection does not call C again.
\* A mirror can hold references to other mirrors, as a list mirror holds its
\* items, so mirrors can form a cycle that reference counts never free. A full
\* collection frees each mirror that no C reference from outside the mirrors
\* and no guest root reaches, together with its object.
EXTENDS Naturals, FiniteSets
CONSTANTS Objects, MaxCollections, CHeap, Bug

\* cell: each object's current cell, 0 once freed. rooted: the objects the guest
\* program reaches. mirrored and rc: each object's mirror and the C references
\* to it from outside the mirrors. holds: the mirrors each mirror references.
\* handle: the cell the mirror's handle names. cbytes: C heap units in use.
\* collections: collections so far. swept: no reference was dropped since the
\* last collection. phase: the calling instruction's step.
\* pending: a stored C result. calls: C calls by the current instruction.
\* paused: the run returned to the host. loaded: an extension has loaded.
\* snapped: a snapshot was taken while one was loaded.
VARIABLES cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
          phase, pending, calls, paused, loaded, snapped
vars == <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
          phase, pending, calls, paused, loaded, snapped>>

Mirrors == {o \in Objects : mirrored[o]}

\* A mirror's reference count: C's own references and those of other mirrors.
Count(r, o) == r[o] + Cardinality({p \in Mirrors : o \in holds[p]})

\* The mirrors that `S` reaches through the references mirrors hold.
RECURSIVE ReachN(_, _)
ReachN(S, n) == IF n = 0 THEN S ELSE ReachN(S \cup UNION {holds[p] : p \in S}, n - 1)
Reach(S) == ReachN(S, Cardinality(Objects))

\* The mirrors that a C reference from outside the mirrors or a guest root keeps.
Live == Reach({o \in Mirrors : rc[o] > 0 \/ o \in rooted})
\* Mirrors that only a cycle of mirrors keeps.
Garbage == Mirrors \ Live

\* The mirrors among `m` that reference counting frees when C's references are
\* `r` and the mirrors' are `h`: the least set whose members have no reference
\* from C or from a mirror outside it.
Unheld(r, m, h, S) == {q \in m : r[q] = 0 /\ \A p \in m \ S : q \notin h[p]}
RECURSIVE FreedN(_, _, _, _, _)
FreedN(r, m, h, S, n) == IF n = 0 THEN S ELSE FreedN(r, m, h, Unheld(r, m, h, S), n - 1)
Freed(r, m, h) == FreedN(r, m, h, {}, Cardinality(Objects) + 1)

Init ==
    /\ cell = [o \in Objects |-> o]
    /\ rooted = Objects
    /\ mirrored = [o \in Objects |-> FALSE]
    /\ rc = [o \in Objects |-> 0]
    /\ holds = [o \in Objects |-> {}]
    /\ handle = [o \in Objects |-> 0]
    /\ cbytes = 0 /\ collections = 0 /\ swept = TRUE
    /\ phase = "idle" /\ pending = FALSE /\ calls = 0
    /\ paused = FALSE /\ loaded = FALSE /\ snapped = FALSE

Frozen == UNCHANGED <<phase, pending, calls, paused, loaded, snapped>>

\* A live object crosses into C, from the guest or through a mirror C holds.
\* A new mirror takes one unit of the C heap. C holds at most two references to
\* one mirror, which bounds the model. "overrun" allocates past the buffer.
Cross(o) ==
    /\ ~paused
    /\ cell[o] # 0
    /\ o \in rooted \/ o \in Reach({p \in Mirrors : rc[p] > 0})
    /\ IF mirrored[o]
       THEN /\ rc[o] < 2 /\ rc' = [rc EXCEPT ![o] = @ + 1]
            /\ UNCHANGED <<mirrored, handle, cbytes>>
       ELSE /\ cbytes < CHeap \/ Bug = "overrun"
            /\ mirrored' = [mirrored EXCEPT ![o] = TRUE]
            /\ rc' = [rc EXCEPT ![o] = 1]
            /\ handle' = [handle EXCEPT ![o] = cell[o]]
            /\ cbytes' = cbytes + 1
    /\ loaded' = TRUE
    /\ UNCHANGED <<cell, rooted, holds, collections, swept, phase, pending, calls,
                   paused, snapped>>

\* Mirror o takes a reference to mirror p, as a list mirror holds an item or a
\* C object a field. o may be p, as for a list that holds itself.
Link(o, p) ==
    /\ ~paused
    /\ mirrored[o] /\ rc[o] > 0
    /\ mirrored[p] /\ rc[p] > 0
    /\ p \notin holds[o]
    /\ holds' = [holds EXCEPT ![o] = @ \cup {p}]
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections, swept>> /\ Frozen

\* C drops a reference. A mirror whose count reaches zero is freed at once, and
\* so is each mirror only it held, except under "leak".
Release(o) ==
    /\ ~paused
    /\ mirrored[o] /\ rc[o] > 0
    /\ rc' = [rc EXCEPT ![o] = @ - 1]
    /\ LET dead == IF Bug = "leak" THEN {} ELSE Freed(rc', Mirrors, holds)
       IN /\ mirrored' = [q \in Objects |-> mirrored[q] /\ q \notin dead]
          /\ holds' = [q \in Objects |-> IF q \in dead THEN {} ELSE holds[q]]
          /\ handle' = [q \in Objects |-> IF q \in dead THEN 0 ELSE handle[q]]
          /\ cbytes' = cbytes - Cardinality(dead)
    /\ swept' = FALSE
    /\ UNCHANGED <<cell, rooted, collections>> /\ Frozen

\* The guest program stops reaching an object.
Drop(o) ==
    /\ ~paused
    /\ o \in rooted
    /\ rooted' = rooted \ {o}
    /\ swept' = FALSE
    /\ UNCHANGED <<cell, mirrored, rc, holds, handle, cbytes, collections>> /\ Frozen

\* The mirrors a collection frees with their objects. "cycle" skips the pass
\* that finds them, so each mirror's handle roots its object as before.
Cyclic == IF Bug = "cycle" THEN {} ELSE Garbage
\* Clearing them drops the references they held, which frees each mirror that
\* only they referenced.
Dead == Cyclic \cup Freed(rc, Mirrors \ Cyclic,
                         [o \in Objects |-> IF o \in Cyclic THEN {} ELSE holds[o]])

Kept(o) == o \in rooted \/ (mirrored[o] /\ o \notin Cyclic /\ Bug # "unrooted")

\* A collection frees unkept objects and garbage mirrors and moves the rest.
\* Inside a C call it makes the instruction rerun. "stale" leaves the handles
\* where they were.
Collect ==
    /\ ~paused
    /\ collections < MaxCollections
    /\ cell' = [o \in Objects |->
                  IF cell[o] # 0 /\ Kept(o)
                  THEN cell[o] + Cardinality(Objects) ELSE 0]
    /\ mirrored' = [o \in Objects |-> mirrored[o] /\ o \notin Dead]
    /\ holds' = [o \in Objects |-> IF o \in Dead THEN {} ELSE holds[o]]
    /\ handle' = [o \in Objects |->
                    IF o \in Dead THEN 0
                    ELSE IF mirrored[o] /\ Bug # "stale" THEN cell'[o] ELSE handle[o]]
    /\ cbytes' = cbytes - Cardinality(Dead)
    /\ collections' = collections + 1
    /\ swept' = TRUE
    /\ phase' = IF phase = "called" THEN "rerun" ELSE phase
    /\ UNCHANGED <<rooted, rc, pending, calls, paused, loaded, snapped>>

\* The instruction calls C once, or finds the pending result of an earlier
\* attempt. "recall" ignores the pending result.
Call ==
    /\ ~paused
    /\ phase \in {"idle", "rerun"}
    /\ IF pending /\ Bug # "recall"
       THEN UNCHANGED calls
       ELSE calls' = calls + 1
    /\ pending' = TRUE /\ phase' = "called"
    /\ UNCHANGED <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
                   paused, loaded, snapped>>

\* The instruction commits the pending result and ends.
Commit ==
    /\ ~paused
    /\ phase = "called"
    /\ phase' = "idle" /\ pending' = FALSE /\ calls' = 0
    /\ UNCHANGED <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
                   paused, loaded, snapped>>

\* Another thread runs between instructions and spends fuel, so a rerun after
\* it no longer finds the pending result. "switch" lets a switch that Python
\* inside C asked for run before the rerun that commits the result.
Switch ==
    /\ ~paused
    /\ phase = "idle" \/ (Bug = "switch" /\ phase = "rerun")
    /\ pending' = (phase # "rerun" /\ pending)
    /\ UNCHANGED <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
                   phase, calls, paused, loaded, snapped>>

\* The run returns to the host between instructions. "pause" also lets it
\* return while C is on the stack.
Pause ==
    /\ phase = "idle" \/ Bug = "pause"
    /\ paused' = TRUE
    /\ UNCHANGED <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
                   phase, pending, calls, loaded, snapped>>

Resume ==
    /\ paused /\ paused' = FALSE
    /\ UNCHANGED <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
                   phase, pending, calls, loaded, snapped>>

\* The host asks for a snapshot. "snap" allows one after an extension loads.
Snapshot ==
    /\ paused /\ (~loaded \/ Bug = "snap")
    /\ snapped' = (snapped \/ loaded)
    /\ UNCHANGED <<cell, rooted, mirrored, rc, holds, handle, cbytes, collections, swept,
                   phase, pending, calls, paused, loaded>>

Next ==
    \/ \E o \in Objects : Cross(o) \/ Release(o) \/ Drop(o)
    \/ \E o, p \in Objects : Link(o, p)
    \/ Collect \/ Call \/ Commit \/ Switch \/ Pause \/ Resume \/ Snapshot

Spec == Init /\ [][Next]_vars

\* X1: a live mirror's object is alive.
Alive == \A o \in Objects : mirrored[o] => cell[o] # 0
\* X2: a live mirror's handle names the object's current cell.
Current == \A o \in Objects : mirrored[o] => handle[o] = cell[o]
\* X3: every mirror has a reference, and after a collection every mirror has
\* one from outside a garbage cycle.
NoIdleMirror ==
    /\ \A o \in Objects : mirrored[o] => Count(rc, o) > 0
    /\ swept => Garbage = {}
\* X4: one C call per instruction.
ExactlyOnce == calls <= 1
\* X5: no pause while C is on the stack.
NoPauseInC == paused => phase = "idle"
\* X6: no snapshot after an extension loads.
NoSnapshotLoaded == ~snapped
\* X7: the C heap fits its buffer.
Bounded == cbytes <= CHeap

\* Witnesses: each must be violated, so TLC shows the state is reachable.
NoRerun == phase # "rerun"
NoFullHeap == cbytes < CHeap
NoMovedMirror == ~(\E o \in Objects : mirrored[o] /\ cell[o] > Cardinality(Objects))
NoGarbageCycle == ~(\E o, p \in Garbage : o # p /\ p \in holds[o] /\ o \in holds[p])
=============================================================================
