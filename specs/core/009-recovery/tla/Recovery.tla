---------------------------- MODULE Recovery ----------------------------
EXTENDS Naturals, Sequences
CONSTANT Drop
VARIABLES phase, prior, event, accepted, recorded, cursor, before, supplied

Receipts == <<3, 1, 2>>
Count == Len(Receipts)

Phases == {"idle", "ready", "reserved", "released", "terminal", "accepted"}
Events == {"spawn", "reserve", "checkpoint", "finish", "suspend_job", "claim", "takeover",
           "accept_effect", "seal_effect"}

Init == /\ phase = "idle" /\ prior = phase
        /\ event = "none" /\ accepted = FALSE
        /\ recorded = FALSE /\ cursor = 0 /\ before = 0 /\ supplied = 0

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

Next == /\ prior' = phase /\ before' = cursor
        /\ (Protocol \/ Record \/ Resume \/ Deliver)

TypeOK == /\ phase \in Phases /\ prior \in Phases
          /\ event \in Events \cup {"none", "record", "resume", "deliver"}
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

WitnessFinish == ~(event = "finish" /\ accepted)
WitnessDelivery == ~(recorded /\ cursor = Count)
=============================================================================
