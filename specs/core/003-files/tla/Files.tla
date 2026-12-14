-------------------------------- MODULE Files --------------------------------
EXTENDS Naturals, Sequences
CONSTANT Bug

\* Descriptor 2 duplicates 1. Open 3 before or after replacing the directory entry.
VARIABLES name, blocks, opened, active, retained, offsets, reads, observed, link, accessed
tree == <<name, blocks, retained>>
handles == <<opened, active, offsets, reads, observed>>
vars == <<tree, handles, link, accessed>>
Init ==
    /\ name = 1 /\ blocks = <<10, 20>>
    /\ opened = 0 /\ active = {1, 2} /\ retained \in BOOLEAN
    /\ offsets = <<0, 0, 0>> /\ reads = <<0, 0, 0>>
    /\ observed = TRUE /\ link = "work" /\ accessed = {}

\* Zero means absence. The first two descriptors hold the original file through a rebind.
Rebind ==
    /\ name = 1 /\ name' \in {0, 2}
    /\ UNCHANGED <<blocks, retained, handles, link, accessed>>
Open ==
    /\ name # 0 /\ opened = 0 /\ opened' = name /\ active' = active \cup {3}
    /\ UNCHANGED <<tree, offsets, reads, observed, link, accessed>>
Close(fd) ==
    /\ fd \in active /\ active' = active \ {fd}
    /\ UNCHANGED <<tree, opened, offsets, reads, observed, link, accessed>>
Original(fd) == IF fd = 3 THEN opened ELSE 1
Handle(fd) == IF Bug = "reopen" THEN name ELSE Original(fd)
Overwrite ==
    /\ blocks[1] = 10 /\ (name = 1 \/ (\E fd \in active : Original(fd) = 1))
    /\ blocks' = [blocks EXCEPT ![1] = 11]
    /\ UNCHANGED <<name, retained, handles, link, accessed>>
Record(fd) == IF Bug = "merge" THEN 1 ELSE IF fd = 2 /\ Bug # "copy" THEN 1 ELSE fd
Value(fd) == IF Handle(fd) = 0 THEN 0 ELSE
             IF Bug = "freeze" /\ fd # 3 THEN 10 ELSE blocks[Handle(fd)]
Read(fd) ==
    /\ fd \in active /\ reads[fd] < 2
    /\ offsets' = [offsets EXCEPT ![Record(fd)] = @ + 1]
    /\ reads' = [reads EXCEPT ![fd] = @ + 1]
    /\ observed' = (observed /\ Value(fd) = blocks[Original(fd)])
    /\ UNCHANGED <<tree, opened, active, link, accessed>>

\* A retained root may outlive the last descriptor. Only inode 1 can become an orphan.
Release ==
    /\ retained /\ retained' = FALSE
    /\ UNCHANGED <<name, blocks, handles, link, accessed>>
Reap ==
    /\ name # 1 /\ blocks[1] # 0 /\ ~retained
    /\ Bug = "early" \/ (\A fd \in active : Handle(fd) # 1)
    /\ blocks' = [blocks EXCEPT ![1] = 0]
    /\ UNCHANGED <<name, retained, handles, link, accessed>>

\* Swap a destination link between check and use. The source always lies under work.
Swap ==
    /\ link = "work" /\ link' = "other"
    /\ UNCHANGED <<tree, handles, accessed>>
Move ==
    /\ link = "work" \/ Bug = "escape"
    /\ accessed' = accessed \cup {link}
    /\ UNCHANGED <<tree, handles, link>>
Next == Rebind \/ Open \/ Overwrite \/ (\E fd \in 1..3 : Read(fd) \/ Close(fd))
        \/ Release \/ Reap \/ Swap \/ Move \/ UNCHANGED vars
Spec == Init /\ [][Next]_vars

Pinned == \A fd \in active : Handle(fd) = Original(fd)
Coherent == observed
Shared == \A fd \in 1..2 : offsets[Record(fd)] = reads[1] + reads[2]
Independent == offsets[Record(3)] = reads[3]
Confined == accessed \subseteq {"work"}
Alive == blocks[1] = 0 => (name # 1 /\ ~retained /\ (\A fd \in active : Original(fd) # 1))
NoOrphan == ~(name = 0 /\ 2 \in active /\ Value(2) = 11 /\ offsets[1] = 3 /\ offsets[3] = 1)
NoReclaim == ~(blocks[1] = 0 /\ active = {3} /\ opened = 2 /\ reads[3] = 1)
=============================================================================
