---------------------------- MODULE Recovery ----------------------------
CONSTANT Drop
VARIABLES phase, prior, event, accepted

Phases == {"idle", "ready", "reserved", "released", "terminal", "accepted"}
Events == {"spawn", "reserve", "checkpoint", "finish", "suspend_job", "claim", "takeover",
           "accept_effect", "seal_effect"}

Init == /\ phase = "idle" /\ prior = phase
        /\ event = "none" /\ accepted = FALSE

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
Next ==
    /\ prior' = phase
    /\ event' \in Events
    /\ LET targets == {p \in Phases : <<phase, event', p>> \in Moves}
       IN /\ accepted' = (targets # {} /\ ~(event' = Drop /\ phase # "ready"))
          /\ phase' \in IF accepted' THEN targets ELSE {phase}

TypeOK == /\ phase \in Phases /\ prior \in Phases /\ event \in Events \cup {"none"}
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
    /\ (prior = "accepted" /\ event # "seal_effect" => ~accepted)

WitnessFinish == ~(event = "finish" /\ accepted)
=============================================================================
