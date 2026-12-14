---------------------------- MODULE Recovery ----------------------------
EXTENDS Naturals, Sequences
CONSTANT Drop
VARIABLES phase, prior, event, accepted, recorded, cursor, before, supplied
VARIABLES files, request, previous, paid, lost, sent, closed, plan, failed

Receipts == <<3, 1, 2>>
Count == Len(Receipts)

Phases == {"idle", "ready", "reserved", "released", "terminal", "accepted"}
Events == {"spawn", "reserve", "checkpoint", "finish", "suspend_job", "claim", "takeover",
           "accept_effect", "seal_effect"}

Init == /\ phase = "idle" /\ prior = phase
        /\ event = "none" /\ accepted = FALSE
        /\ recorded = FALSE /\ cursor = 0 /\ before = 0 /\ supplied = 0
        /\ files = FALSE /\ request = 0 /\ previous = 0 /\ paid = 0 /\ lost = 0
        /\ sent = 0 /\ closed = 0 /\ plan = "none" /\ failed = FALSE

\* A takeover event carries the host's authorization and payment.
Moves == {<<"idle", "spawn", "ready">>,
          <<"ready", "reserve", "reserved">>,
          <<"reserved", "checkpoint", "ready">>,
          <<"reserved", "finish", "terminal">>,
          <<"ready", "suspend_job", "released">>,
          <<"released", "claim", "ready">>,
          <<"ready", "takeover", "ready">>,
          <<"reserved", "takeover", "ready">>,
          <<"ready", "accept_effect", "accepted">>,
          <<"accepted", "seal_effect", "terminal">>}

\* Include refusals and distinguish a successful takeover from a refusal at ready.
Protocol ==
    /\ ~recorded
    /\ UNCHANGED <<recorded, cursor, supplied>>
    /\ event' \in Events
    /\ LET targets == {p \in Phases : <<phase, event', p>> \in Moves}
       IN /\ accepted' = (targets # {} /\ ~(event' = Drop /\ phase # "ready"))
          /\ phase' \in IF accepted' THEN targets ELSE {phase}

\* Incomplete takeover uses seal_effect. Once every receipt exists, resume preserves the suffix.
Record == /\ ~recorded /\ phase = "accepted" /\ recorded' = TRUE
          /\ event' = "record" /\ accepted' = TRUE
          /\ UNCHANGED <<phase, cursor, supplied>>
Resume == /\ recorded /\ event' = "resume" /\ accepted' = (phase = "accepted")
          /\ supplied' = 0 /\ UNCHANGED <<phase, cursor, recorded>>
Deliver ==
    /\ recorded /\ recorded' = TRUE /\ event' = "deliver"
    /\ supplied' \in 1..Count
    /\ accepted' = (cursor < Count /\ (Drop = "order" \/ Receipts[cursor + 1] = supplied'))
    /\ cursor' = IF accepted' THEN cursor + 1 ELSE cursor
    /\ phase' = IF cursor' = Count THEN "terminal" ELSE phase

\* Two instructions each raise a distinct request. The search permits five charges.
StartFiles == /\ phase = "idle" /\ files' = TRUE /\ event' = "files"
              /\ phase' = "ready" /\ accepted' = TRUE
              /\ UNCHANGED <<recorded, cursor, supplied>>

Attempts == {"pay", "run", "approve", "settle", "replace"}
Decide(e, id) ==
    CASE e = "pay" /\ phase = "ready" /\ request = 0 -> "reserve"
      [] e = "run" /\ phase = "reserved" /\ request = 0 -> "advance"
      [] e = "approve" /\ phase = "ready" /\ request = id -> "dispatch"
      [] e = "settle" /\ phase = "reserved" /\ request = id -> "settle"
      [] e = "replace" /\ phase = "reserved" /\ request # 0 ->
            IF Drop = "reopen" THEN "claim" ELSE "uncertain"
      [] e = "replace" /\ (phase = "ready" \/ (phase = "reserved" /\ request = 0)) -> "claim"
      [] OTHER -> "none"

Bit(b) == IF b THEN 1 ELSE 0
FileStep ==
    /\ files /\ UNCHANGED <<files, recorded, cursor>>
    /\ event' \in Attempts
    /\ supplied' \in IF event' \in {"approve", "settle"} THEN 1..2 ELSE {0}
    /\ plan' = Decide(event', supplied')
    /\ accepted' = (plan' # "none")
    /\ paid' = paid + Bit(plan' \in {"reserve", "dispatch"}) /\ paid' <= 5
    /\ lost' = lost + Bit(plan' = "claim" /\ phase = "reserved" /\ request = 0)
    /\ sent' = sent + Bit(plan' = "dispatch")
    /\ closed' = closed + Bit(plan' \in {"settle", "uncertain"})
    /\ failed' = (failed \/ plan' = "uncertain")
    /\ request' = CASE plan' = "advance" -> closed + 1
                    [] closed' # closed -> 0
                    [] OTHER -> request
    /\ phase' = CASE ~accepted' -> phase
                  [] paid' > paid -> "reserved"
                  [] accepted' /\ (failed' \/ closed' = 2) -> "terminal"
                  [] OTHER -> "ready"

Next == /\ prior' = phase /\ before' = cursor /\ previous' = request
        /\ (FileStep \/ (~files /\ UNCHANGED <<request, paid, lost, sent, closed, plan, failed>>
              /\ (StartFiles \/ (UNCHANGED files /\ (Protocol \/ Record \/ Resume \/ Deliver)))))

TypeOK == /\ phase \in Phases /\ prior \in Phases
          /\ event \in Events \cup Attempts \cup {"none", "record", "resume", "deliver", "files"}
          /\ accepted \in BOOLEAN /\ (~accepted => phase = prior)

Requires(e, sources, target) ==
    event = e => (accepted = (prior \in sources) /\ (accepted => phase = target))

Reservation ==
    /\ Requires("spawn", {"idle"}, "ready")
    /\ Requires("reserve", {"ready"}, "reserved")
    /\ Requires("checkpoint", {"reserved"}, "ready")
Handoff ==
    /\ Requires("suspend_job", {"ready"}, "released")
    /\ Requires("claim", {"released"}, "ready")
Takeover == Requires("takeover", {"ready", "reserved"}, "ready")
FinalReceipt ==
    /\ Requires("finish", {"reserved"}, "terminal")
    /\ (prior = "terminal" => (~accepted /\ phase = prior))
SingleEffect ==
    /\ Requires("accept_effect", {"ready"}, "accepted")
    /\ Requires("seal_effect", {"accepted"}, "terminal")
    /\ (prior = "accepted" /\ event \in Events /\ event # "seal_effect" => ~accepted)

OrderedDelivery ==
    /\ cursor \in 0..Count
    /\ (recorded => phase = (IF cursor = Count THEN "terminal" ELSE "accepted"))
    /\ (event = "deliver" => accepted = (<<before + 1, supplied>> \in
           {<<i, Receipts[i]>> : i \in 1..Count}))
    /\ cursor = (IF event = "deliver" /\ accepted THEN before + 1 ELSE before)

FileReservation == files =>
    /\ sent = closed + Bit(phase = "reserved" /\ request # 0)
    /\ paid = lost + sent + closed + Bit(request # 0) + Bit(phase = "reserved" /\ request = 0)
    /\ (request # 0 => request = closed + 1)
    /\ (plan = "dispatch") = (event = "approve" /\ supplied = previous /\ prior = "ready")
    /\ (plan = "settle") = (event = "settle" /\ supplied = previous /\ prior = "reserved")
    /\ (plan = "uncertain") = (event = "replace" /\ prior = "reserved" /\ previous # 0)
    /\ (plan = "uncertain" => failed)
    /\ (previous # 0 /\ plan \notin {"settle", "uncertain"} => request = previous)
    /\ (plan \in {"settle", "uncertain"} => request = 0)
    /\ (event \in {"pay", "run"} /\ previous # 0 => ~accepted)
    /\ (failed => phase = "terminal" /\ request = 0)

WitnessLost == ~(failed /\ lost = 1 /\ closed = 2)
WitnessFiles == ~(files /\ ~failed /\ closed = 2)
WitnessFinish == ~(event = "finish" /\ accepted)
WitnessDelivery == ~(recorded /\ cursor = Count)
=============================================================================
