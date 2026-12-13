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
Init ==
    /\ seq = 0 /\ rev = 1 /\ root = 0 /\ history = <<0>> /\ stage = None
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
VARIABLES charged, saved, intent, sent, logged
progress == <<charged, saved, intent, sent, logged>>
all == <<vars, progress>>
Clean == charged = 0 /\ saved = None /\ intent = FALSE /\ sent = FALSE /\ logged = {}
Spec == Init /\ Clean /\ [][Next /\ UNCHANGED progress]_all
Admit ==
    /\ seq = 0 /\ Begin /\ charged' = 1
    /\ UNCHANGED <<saved, intent, sent, logged>>
SaveIntent ==
    /\ owners = {0} /\ stage # None /\ ~intent /\ Advance
    /\ intent' = TRUE /\ saved' = IF Bug = "gap" THEN None ELSE stage
    /\ Stable /\ UNCHANGED <<root, stage, lease, fork, fault, charged, sent, logged>>
Dispatch ==
    /\ intent /\ ~sent /\ (owners = {0} \/ Bug = "dispatch")
    /\ sent' = TRUE /\ fault' = IF owners = {0} THEN fault ELSE "dispatch"
    /\ UNCHANGED <<head, lease, fork, charged, saved, intent, logged>>
\* A provider can return proof after the old worker loses authority.
Record ==
    /\ sent /\ logged = {} /\ receipt = "" /\ logged' = owners
    /\ UNCHANGED <<vars, charged, saved, intent, sent>>
Takeover(i) ==
    /\ owners = {0} /\ stage # None /\ Advance
    /\ ticket' = seq /\ owners' = {i} /\ stage' = saved
    /\ charged' = IF Bug = "refund" THEN 0 ELSE charged
    /\ Stable /\ UNCHANGED <<root, fork, fault, saved, intent, sent, logged>>
Recover ==
    /\ ticket # None /\ receipt = ""
    /\ IF intent /\ logged = {} /\ Bug # "guess" THEN Finish(root, "uncertain")
       ELSE IF stage = None THEN Finish(root, "interrupted")
       ELSE Finish(stage, "exit7")
    /\ UNCHANGED <<fault, progress>>
Cut == Admit \/ SaveIntent \/ Dispatch \/ Record \/ (\E i \in 1..2 : Takeover(i))
       \/ Recover \/ (Late /\ UNCHANGED progress) \/ UNCHANGED all
Recovery == Init /\ Clean /\ [][Cut]_all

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
NoTransfer == ~(owners = {2} /\ receipt = "exit7" /\ rev = 2 /\ stage = None /\ ticket = 1)
NoABA == ~(base = 1 /\ review # None /\ history = <<0, 1, 0>> /\ stage = None)
NoLostReply == ~(sent /\ receipt = "uncertain")
NoReconcile == ~(logged = {2} /\ receipt = "exit7" /\ root = 1)
=============================================================================
