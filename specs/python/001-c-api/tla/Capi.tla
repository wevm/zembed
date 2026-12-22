-------------------------------- MODULE Capi ----------------------------------
\* Guest objects in a moving arena, their mirrors in a C heap that never moves,
\* and the instruction that calls a C function. A collection frees every object
\* that neither the guest nor a live mirror keeps, and moves every survivor to a
\* fresh cell. C reaches a guest object only through its mirror's handle, which
\* the collection rewrites. An instruction that calls C stores the result as a
\* pending result, so a rerun after a collection does not call C again.
EXTENDS Naturals, FiniteSets
CONSTANTS Objects, MaxCollections, CHeap, Bug

\* cell: each object's current cell, 0 once freed. rooted: the objects the guest
\* program reaches. mirrored and rc: each object's mirror and its C references.
\* handle: the cell the mirror's handle names. cbytes: C heap units in use.
\* collections: collections so far. phase: the calling instruction's step.
\* pending: a stored C result. calls: C calls by the current instruction.
\* paused: the run returned to the host. loaded: an extension has loaded.
\* snapped: a snapshot was taken while one was loaded.
VARIABLES cell, rooted, mirrored, rc, handle, cbytes, collections,
          phase, pending, calls, paused, loaded, snapped
vars == <<cell, rooted, mirrored, rc, handle, cbytes, collections,
          phase, pending, calls, paused, loaded, snapped>>

Init ==
    /\ cell = [o \in Objects |-> o]
    /\ rooted = Objects
    /\ mirrored = [o \in Objects |-> FALSE]
    /\ rc = [o \in Objects |-> 0]
    /\ handle = [o \in Objects |-> 0]
    /\ cbytes = 0 /\ collections = 0
    /\ phase = "idle" /\ pending = FALSE /\ calls = 0
    /\ paused = FALSE /\ loaded = FALSE /\ snapped = FALSE

Frozen == UNCHANGED <<phase, pending, calls, paused, loaded, snapped>>

\* A live object crosses into C. A new mirror takes one unit of the C heap.
\* C holds at most two references to one mirror, which bounds the model.
\* "overrun" allocates past the buffer.
Cross(o) ==
    /\ ~paused
    /\ cell[o] # 0 /\ (o \in rooted \/ (mirrored[o] /\ rc[o] > 0))
    /\ IF mirrored[o]
       THEN /\ rc[o] < 2 /\ rc' = [rc EXCEPT ![o] = @ + 1]
            /\ UNCHANGED <<mirrored, handle, cbytes>>
       ELSE /\ cbytes < CHeap \/ Bug = "overrun"
            /\ mirrored' = [mirrored EXCEPT ![o] = TRUE]
            /\ rc' = [rc EXCEPT ![o] = 1]
            /\ handle' = [handle EXCEPT ![o] = cell[o]]
            /\ cbytes' = cbytes + 1
    /\ loaded' = TRUE
    /\ UNCHANGED <<cell, rooted, collections, phase, pending, calls, paused, snapped>>

\* C drops a reference. The last one frees the mirror, except under "leak".
Release(o) ==
    /\ ~paused
    /\ mirrored[o] /\ rc[o] > 0
    /\ rc' = [rc EXCEPT ![o] = @ - 1]
    /\ IF rc[o] = 1 /\ Bug # "leak"
       THEN /\ mirrored' = [mirrored EXCEPT ![o] = FALSE]
            /\ handle' = [handle EXCEPT ![o] = 0]
            /\ cbytes' = cbytes - 1
       ELSE UNCHANGED <<mirrored, handle, cbytes>>
    /\ UNCHANGED <<cell, rooted, collections>> /\ Frozen

\* The guest program stops reaching an object.
Drop(o) ==
    /\ ~paused
    /\ o \in rooted
    /\ rooted' = rooted \ {o}
    /\ UNCHANGED <<cell, mirrored, rc, handle, cbytes, collections>> /\ Frozen

Kept(o) == o \in rooted \/ (mirrored[o] /\ Bug # "unrooted")

\* A collection frees unkept objects and moves the rest. Inside a C call it
\* makes the instruction rerun. "stale" leaves the handles where they were.
Collect ==
    /\ ~paused
    /\ collections < MaxCollections
    /\ cell' = [o \in Objects |->
                  IF cell[o] # 0 /\ Kept(o)
                  THEN cell[o] + Cardinality(Objects) ELSE 0]
    /\ handle' = [o \in Objects |->
                    IF mirrored[o] /\ Bug # "stale" THEN cell'[o] ELSE handle[o]]
    /\ collections' = collections + 1
    /\ phase' = IF phase = "called" THEN "rerun" ELSE phase
    /\ UNCHANGED <<rooted, mirrored, rc, cbytes, pending, calls, paused, loaded, snapped>>

\* The instruction calls C once, or finds the pending result of an earlier
\* attempt. "recall" ignores the pending result.
Call ==
    /\ ~paused
    /\ phase \in {"idle", "rerun"}
    /\ IF pending /\ Bug # "recall"
       THEN UNCHANGED calls
       ELSE calls' = calls + 1
    /\ pending' = TRUE /\ phase' = "called"
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections, paused, loaded, snapped>>

\* The instruction commits the pending result and ends.
Commit ==
    /\ ~paused
    /\ phase = "called"
    /\ phase' = "idle" /\ pending' = FALSE /\ calls' = 0
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections, paused, loaded, snapped>>

\* Another thread runs between instructions and spends fuel, so a rerun after
\* it no longer finds the pending result. "switch" lets a switch that Python
\* inside C asked for run before the rerun that commits the result.
Switch ==
    /\ ~paused
    /\ phase = "idle" \/ (Bug = "switch" /\ phase = "rerun")
    /\ pending' = (phase # "rerun" /\ pending)
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections,
                   phase, calls, paused, loaded, snapped>>

\* The run returns to the host between instructions. "pause" also lets it
\* return while C is on the stack.
Pause ==
    /\ phase = "idle" \/ Bug = "pause"
    /\ paused' = TRUE
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections,
                   phase, pending, calls, loaded, snapped>>

Resume ==
    /\ paused /\ paused' = FALSE
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections,
                   phase, pending, calls, loaded, snapped>>

\* The host asks for a snapshot. "snap" allows one after an extension loads.
Snapshot ==
    /\ paused /\ (~loaded \/ Bug = "snap")
    /\ snapped' = (snapped \/ loaded)
    /\ UNCHANGED <<cell, rooted, mirrored, rc, handle, cbytes, collections,
                   phase, pending, calls, paused, loaded>>

Next ==
    \/ \E o \in Objects : Cross(o) \/ Release(o) \/ Drop(o)
    \/ Collect \/ Call \/ Commit \/ Switch \/ Pause \/ Resume \/ Snapshot

Spec == Init /\ [][Next]_vars

\* X1: a referenced mirror's object is alive.
Alive == \A o \in Objects : (mirrored[o] /\ rc[o] > 0) => cell[o] # 0
\* X2: a live mirror's handle names the object's current cell.
Current == \A o \in Objects : mirrored[o] => handle[o] = cell[o]
\* X3: every mirror has a C reference.
NoIdleMirror == \A o \in Objects : mirrored[o] => rc[o] > 0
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
=============================================================================
