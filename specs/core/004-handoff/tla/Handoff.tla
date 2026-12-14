------------------------------- MODULE Handoff --------------------------------
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Bug

\* The history and expected receipt are observations, independent of the durable head.
VARIABLES seq, rev, root, history, stage, receipt, expected, ticket, owners,
          base, stamp, seen, review, branch, fault
head == <<seq, rev, root, history, stage, receipt, expected>>
lease == <<ticket, owners>>
fork == <<base, stamp, seen, review, branch>>
vars == <<head, lease, fork, fault>>
None == 9
Init(value) ==
    /\ seq = 0 /\ rev = 1 /\ root = value /\ history = <<value>> /\ stage = None
    /\ receipt = "" /\ expected = "" /\ ticket = None /\ owners = {0}
    /\ base = 0 /\ stamp = 0 /\ seen = None /\ review = None /\ branch = None
    /\ fault = ""
Advance == seq < 7 /\ seq' = seq + 1
Stable == UNCHANGED <<rev, history, receipt, expected>>
Begin ==
    /\ stage = None /\ Advance /\ stage' \in 0..1
    /\ Stable /\ UNCHANGED <<root, lease, fork, fault>>
Suspend ==
    /\ stage # None /\ ticket = None /\ Advance
    /\ ticket' = seq /\ owners' = {} /\ root' = IF Bug = "publish" THEN stage ELSE root
    /\ Stable /\ UNCHANGED <<stage, fork, fault>>
Restore(i) ==
    /\ ticket # None /\ i \notin owners /\ Advance
    /\ seq = ticket + 1 \/ Bug = "double"
    /\ owners' = owners \cup {i}
    /\ Stable /\ UNCHANGED <<root, stage, ticket, fork, fault>>
Finish(value, result) ==
    /\ Advance /\ Len(history) < 4 /\ stage' = None /\ root' = value
    /\ rev' = IF root = value THEN rev ELSE rev + 1
    /\ history' = IF root = value THEN history ELSE Append(history, value)
    /\ expected' = result
    /\ receipt' = IF Bug = "split" THEN receipt ELSE result
    /\ UNCHANGED <<lease, fork>>
Stop ==
    /\ stage # None /\ UNCHANGED fault
    /\ Finish(stage, "exit7") \/ Finish(root, "cancel")
Late ==
    /\ ticket # None /\ stage # None /\ (ticket = seq \/ Bug = "unfenced")
    /\ Finish(stage, "exit7") /\ fault' = "old"

Fork ==
    /\ base = 0 /\ base' = rev /\ stamp' = seq
    /\ seen' = IF Bug = "leak" /\ stage # None THEN stage ELSE root
    /\ branch' = seen' /\ UNCHANGED <<head, lease, review, fault>>
Edit ==
    /\ base # 0 /\ branch' = 1 - branch
    /\ UNCHANGED <<head, lease, base, stamp, seen, review, fault>>
Review ==
    /\ base # 0 /\ review = None /\ branch # seen /\ review' = branch
    /\ UNCHANGED <<head, lease, base, stamp, seen, branch, fault>>
Matches == IF Bug = "digest" THEN seen = root
           ELSE IF Bug = "stamp" THEN stamp = seq ELSE base = rev
Apply ==
    /\ stage = None /\ review # None /\ Matches
    /\ Finish(IF Bug = "live" THEN branch ELSE review, expected)
    /\ fault' = IF base # Len(history) THEN "stale" ELSE IF root' # review THEN "changed" ELSE fault
Next ==
    \/ owners # {} /\ (Begin \/ Suspend \/ Stop \/ Fork \/ Apply)
    \/ (\E i \in 1..2 : Restore(i)) \/ Late \/ Edit \/ Review \/ UNCHANGED vars

\* A second walk cuts the first job without Suspend. Its only poll costs one unit.
\* The old driver can pause between saving intent and entering the dispatcher.
\* Dispatch appends B and returns the new bytes. A peer can append C before delivery.
VARIABLES charged, saved, intent, sent, logged, binding, live, peer, reply, delivered
mount == <<binding, live, peer, reply, delivered>>
progress == <<charged, saved, intent, sent, logged, mount>>
VARIABLES order, run, snap, lost, author, late
stream == <<order, run, snap, lost, author, late>>
Idle == order = <<>> /\ run = None /\ snap = None /\ lost = FALSE /\ author = None /\ late = <<>>
all == <<vars, progress, stream>>
Clean == /\ charged = 0 /\ saved = None /\ intent = FALSE /\ sent = FALSE /\ logged = {}
         /\ binding = 1 /\ live = <<"A">> /\ peer = FALSE /\ reply = <<>> /\ delivered = <<>>
Spec == Init(0) /\ Clean /\ Idle /\ [][Next /\ UNCHANGED <<progress, stream>>]_all
Admit ==
    /\ seq = 0 /\ Begin /\ charged' = 1
    /\ UNCHANGED <<saved, intent, sent, logged, mount>>
SaveIntent ==
    /\ owners = {0} /\ stage # None /\ ~intent /\ Advance
    /\ intent' = TRUE /\ saved' = IF Bug = "gap" THEN None ELSE stage
    /\ Stable /\ UNCHANGED <<root, stage, lease, fork, fault, charged, sent, logged, mount>>
Dispatch ==
    /\ intent /\ ~sent /\ (owners = {0} \/ Bug = "dispatch")
    /\ sent' = TRUE /\ fault' = IF owners = {0} THEN fault ELSE "dispatch"
    /\ live' = Append(live, "B") /\ reply' = live'
    /\ UNCHANGED <<head, lease, fork, charged, saved, intent, logged, binding, peer, delivered>>
PeerAppend ==
    /\ sent /\ ~peer /\ receipt = "" /\ live' = Append(live, "C") /\ peer' = TRUE
    /\ UNCHANGED <<vars, charged, saved, intent, sent, logged, binding, reply, delivered>>
\* A provider can return proof after the old worker loses authority.
Record ==
    /\ sent /\ logged = {} /\ receipt = "" /\ logged' = owners
    /\ UNCHANGED <<vars, charged, saved, intent, sent, mount>>
Takeover(i) ==
    /\ owners = {0} /\ stage # None /\ Advance
    /\ binding' \in {1, 2} /\ (binding' = binding \/ Bug = "redirect")
    /\ live' = IF Bug = "rewind" THEN <<"A">> ELSE live
    /\ ticket' = seq /\ owners' = {i} /\ stage' = saved
    /\ charged' = IF Bug = "refund" THEN 0 ELSE charged
    /\ Stable /\ UNCHANGED <<root, fork, fault, saved, intent, sent, logged>>
    /\ UNCHANGED <<peer, reply, delivered>>
Recover ==
    /\ ticket # None /\ receipt = ""
    /\ IF intent /\ logged = {} /\ Bug # "guess" THEN Finish(root, "uncertain")
       ELSE IF stage = None THEN Finish(root, "interrupted")
       ELSE Finish(stage, "exit7")
    /\ delivered' = IF logged = {} THEN <<>> ELSE IF Bug = "reread" THEN live ELSE reply
    /\ UNCHANGED <<fault, charged, saved, intent, sent, logged, binding, live, peer, reply>>
Cut == Admit \/ SaveIntent \/ Dispatch \/ PeerAppend \/ Record \/ (\E i \in 1..2 : Takeover(i))
       \/ Recover \/ (Late /\ UNCHANGED progress) \/ UNCHANGED all
Recovery == Init(0) /\ Clean /\ Idle /\ [][Cut /\ UNCHANGED stream]_all

\* Two recorded replies determine a two-byte write. The reader can drain the one-byte
\* pipe before the writer receives its count. Only private work can roll back.
Empty == [seen |-> <<>>, offset |-> 0, ack |-> FALSE, pipe |-> <<>>, out |-> <<>>]
Ready == receipt = "" /\ owners # {}
Complete == run.offset = 2 /\ run.pipe = <<>> /\ ~run.ack
Step ==
    /\ Ready
    /\ \/ /\ Len(run.seen) < 2
          /\ LET replies == IF lost /\ Bug = "sort" /\ snap.seen = <<>>
                            THEN <<"A", "B">> ELSE order
             IN run' = [run EXCEPT !.seen = Append(@, replies[Len(@) + 1])]
       \/ /\ Len(run.seen) = 2 /\ run.offset < 2 /\ ~run.ack /\ run.pipe = <<>>
          /\ run' = [run EXCEPT !.pipe = <<run.seen[run.offset + 1]>>, !.ack = TRUE]
       \/ /\ run.pipe # <<>>
          /\ run' = [run EXCEPT !.out = @ \o run.pipe, !.pipe = <<>>]
       \/ /\ run.ack /\ ~(Bug = "stranded" /\ lost /\ snap.ack /\ snap.pipe = <<>>)
          /\ run' = [run EXCEPT !.offset = @ + 1, !.ack = FALSE]
    /\ UNCHANGED <<snap, owners, lost, root, receipt, author, late>>
Save == /\ Ready /\ ~lost /\ snap # run /\ snap' = run
        /\ UNCHANGED <<run, owners, lost, root, receipt, author, late>>
LoseDriver ==
    /\ Ready /\ ~lost /\ lost' = TRUE /\ owners' = {}
    /\ late' = IF Complete THEN run.out ELSE <<>>
    /\ run' = IF Bug = "drop" /\ snap.ack /\ snap.pipe = <<>>
              THEN [snap EXCEPT !.ack = FALSE] ELSE snap
    /\ UNCHANGED <<snap, root, receipt, author>>
Claim(i) == /\ lost /\ receipt = "" /\ i \notin owners
            /\ owners = {} \/ Bug = "dual"
            /\ owners' = owners \cup {i}
            /\ UNCHANGED <<run, snap, lost, root, receipt, author, late>>
Publish(i, bytes) ==
    /\ Ready /\ (i \in owners \/ Bug = "old")
    /\ root' = bytes /\ author' = i
    /\ receipt' = IF Bug = "partial" THEN "" ELSE "exit"
    /\ UNCHANGED <<run, snap, owners, lost, late>>
Cancel == /\ Ready /\ receipt' = "cancel"
          /\ UNCHANGED <<run, snap, owners, lost, root, author, late>>
Fixed == UNCHANGED <<order, seq, rev, history, stage, expected, ticket, fork, fault, progress>>
Drive ==
    /\ Step \/ (Complete /\ \E i \in owners : Publish(i, run.out)) \/ (\E i \in 1..2 : Claim(i))
    /\ Fixed
Interrupt == (Save \/ LoseDriver \/ (late # <<>> /\ Publish(0, late)) \/ Cancel) /\ Fixed
Pipeline ==
    /\ Init(<<>>) /\ Clean /\ order \in {<<"A", "B">>, <<"B", "A">>}
    /\ run = Empty /\ snap = Empty /\ lost = FALSE /\ author = None /\ late = <<>>
    /\ [][Drive \/ Interrupt \/ UNCHANGED all]_all /\ WF_all(Drive)

Visible == root = history[Len(history)] /\ rev = Len(history)
Paired == receipt = expected
Isolated == base = 0 \/ seen = history[base]
Reviewed == fault # "changed"
Fresh == fault # "stale"
NoFalseConflict == (stage = None /\ review # None /\ base = Len(history)) => Matches
Exclusive == Cardinality(owners) <= 1
Fenced == fault # "old"
Checkpointed == intent => saved # None /\ (owners = {0} => saved = stage)
Authorized == fault # "dispatch"
Debited == seq > 0 => charged = 1
Evidence == receipt # "" =>
    IF logged # {} THEN receipt = "exit7" /\ root = saved
    ELSE root = 0 /\ receipt = (IF intent THEN "uncertain" ELSE "interrupted")
Bound == binding = 1
Live == live = IF peer THEN <<"A", "B", "C">> ELSE IF sent THEN <<"A", "B">> ELSE <<"A">>
Original == delivered = IF receipt = "exit7" THEN <<"A", "B">> ELSE <<>>
Ordered == run.seen = SubSeq(order, 1, Len(run.seen))
Credit == run.out \o run.pipe = SubSeq(order, 1, run.offset + IF run.ack THEN 1 ELSE 0)
Settles == <>(receipt # "")
Current == receipt = "exit" => author \in owners
Published == IF receipt = "exit" THEN root = order ELSE root = <<>>
NoTransfer == ~(owners = {2} /\ receipt = "exit7" /\ rev = 2 /\ stage = None /\ ticket = 1)
NoABA == ~(base = 1 /\ review # None /\ history = <<0, 1, 0>> /\ stage = None)
NoLostReply == ~(sent /\ receipt = "uncertain")
NoReconcile == ~(logged = {2} /\ receipt = "exit7" /\ root = 1)
NoPeer == ~(delivered = <<"A", "B">> /\ live = <<"A", "B", "C">> /\ logged = {0})
NoDrain == ~(owners = {2} /\ snap.out = <<"B">> /\ snap.offset = 0 /\ snap.ack /\ receipt = "exit")
NoRollback == ~(owners = {1} /\ snap.out = <<"A">> /\ receipt = "cancel")
=============================================================================
