------------------------------- MODULE Takeover -------------------------------
\* Owners of one stored head, its owner generation and its network receipts.
\* One head holds files and receipts, so one token fences both. Each takeover
\* raises the generation, and each receipt records the generation that claimed it.
EXTENDS Naturals, FiniteSets
CONSTANTS Procs, Effects, MaxGen, MaxTok, Bug

\* gen: the head's generation. tok: the head's token, raised by every commit.
\* own[p]: the generation p owns (0 when p holds no head) and the token it read.
\* rc[e]: the newest receipt of effect e. permit: hops a fresh claim let go out.
\* reply: hops whose reply landed. sent[e]: requests that left. released[e]:
\* reconciliations that found a request never left. heard[e]: the last claim's
\* decision. stale: an owner below the head's generation committed.
VARIABLES gen, tok, own, rc, permit, reply, sent, released, heard, stale, last
vars == <<gen, tok, own, rc, permit, reply, sent, released, heard, stale, last>>

None == [s |-> "none", by |-> 0, how |-> "", who |-> 0]

Init ==
    /\ gen = 1 /\ tok = 1
    /\ own = [p \in Procs |-> IF p = CHOOSE q \in Procs : TRUE
                              THEN [g |-> 1, t |-> 1] ELSE [g |-> 0, t |-> 0]]
    /\ rc = [e \in Effects |-> None]
    /\ permit = {} /\ reply = {}
    /\ sent = [e \in Effects |-> 0] /\ released = [e \in Effects |-> 0]
    /\ heard = [e \in Effects |-> ""] /\ stale = FALSE
    /\ last = <<"Init", "", "", "">>

Live(p) == own[p].g # 0
\* A commit is a swap at the token the owner read. Only the head's token wins.
Current(p) == Live(p) /\ own[p].t = tok /\ tok < MaxTok
Commit1(p) ==
    /\ tok' = tok + 1
    /\ own' = [own EXCEPT ![p].t = tok + 1]
    /\ stale' = (stale \/ own[p].g < gen)

\* The receipt an owner of generation g reads for e. Effect IDs never name a
\* generation, so a new owner finds an earlier owner's receipt.
Seen(e, g) == IF Bug = "rekey" /\ rc[e].by # g THEN None ELSE rc[e]

\* takeover.claim: only no receipt, or a released one, lets the hop go out.
Decide(r) ==
    CASE r.s = "none" -> "fresh"
      [] r.s = "released" -> "fresh"
      [] r.s = "saved" -> IF Bug = "hide" THEN "uncertain" ELSE "saved"
      [] r.s = "claimed" -> IF Bug = "resend" THEN "fresh" ELSE "uncertain"

\* takeover.successor
Next1(g) == IF Bug = "reuse" THEN g ELSE g + 1

\* A new process claims the head at its current token, which it reads fresh.
Takeover(p) ==
    /\ ~Live(p) /\ gen < MaxGen /\ tok < MaxTok
    /\ gen' = Next1(gen) /\ tok' = tok + 1
    /\ own' = [own EXCEPT ![p] = [g |-> Next1(gen), t |-> tok + 1]]
    /\ rc' = IF Bug = "drop" THEN [e \in Effects |-> None] ELSE rc
    /\ last' = <<"Takeover", p, "", "">>
    /\ UNCHANGED <<permit, reply, sent, released, heard, stale>>

\* A kill before dispatch, after send or after receipt: the process stops, and
\* its permits and landed replies stop with it.
Crash(p) ==
    /\ Live(p)
    /\ own' = [own EXCEPT ![p] = [g |-> 0, t |-> 0]]
    /\ permit' = {x \in permit : x[1] # p}
    /\ reply' = {x \in reply : x[1] # p}
    /\ last' = <<"Crash", p, "", "">>
    /\ UNCHANGED <<gen, tok, rc, sent, released, heard, stale>>

\* The defect a unified head removes: a journal that reloads the latest token
\* and retries a refused commit.
Reload(p) ==
    /\ Bug = "reload" /\ Live(p) /\ own[p].t # tok
    /\ own' = [own EXCEPT ![p].t = tok]
    /\ last' = <<"Reload", p, "", "">>
    /\ UNCHANGED <<gen, tok, rc, permit, reply, sent, released, heard, stale>>

\* A file commit leaves every receipt in the head.
Write(p) ==
    /\ Current(p) /\ Commit1(p)
    /\ last' = <<"Write", p, "", "">>
    /\ UNCHANGED <<gen, rc, permit, reply, sent, released, heard>>

Claim(p, e) ==
    /\ Live(p)
    /\ LET d == Decide(Seen(e, own[p].g)) IN
       IF d = "fresh"
       THEN /\ Current(p) /\ Commit1(p)
            /\ rc' = [rc EXCEPT ![e] = [s |-> "claimed", by |-> own[p].g,
                                        how |-> "", who |-> 0]]
            /\ permit' = permit \cup {<<p, own[p].g, e>>}
            /\ heard' = [heard EXCEPT ![e] = "fresh"]
            /\ UNCHANGED <<gen, reply, sent, released>>
       ELSE /\ heard' = [heard EXCEPT ![e] = d]
            /\ UNCHANGED <<gen, tok, own, rc, permit, reply, sent, released, stale>>
    /\ last' = <<"Claim", p, e, "">>

Send(p, e) ==
    /\ \E x \in permit : x[1] = p /\ x[3] = e
    /\ LET x == CHOOSE y \in permit : y[1] = p /\ y[3] = e IN
       /\ permit' = permit \ {x}
       /\ reply' = reply \cup {x}
    /\ sent' = [sent EXCEPT ![e] = sent[e] + 1]
    /\ last' = <<"Send", p, e, "">>
    /\ UNCHANGED <<gen, tok, own, rc, released, heard, stale>>

\* takeover.finish: only the claimant saves its reply, and only once.
Finish(p, e) ==
    /\ \E x \in reply : x[1] = p /\ x[3] = e /\ x[2] = own[p].g
    /\ Current(p) /\ rc[e].s = "claimed" /\ rc[e].by = own[p].g
    /\ Commit1(p)
    /\ rc' = [rc EXCEPT ![e] = [s |-> "saved", by |-> rc[e].by, how |-> "reply",
                                who |-> own[p].g]]
    /\ reply' = {x \in reply : ~(x[1] = p /\ x[3] = e)}
    /\ heard' = [heard EXCEPT ![e] = ""]
    /\ last' = <<"Finish", p, e, "">>
    /\ UNCHANGED <<gen, permit, sent, released>>

\* takeover.reconcile: outside evidence settles only a fenced claimant's hop.
\* The evidence is true: a reply exists only for a request that left, and a
\* request that never left has no permit that could still send it.
Settles(p, e) ==
    /\ rc[e].s = "claimed"
    /\ IF Bug = "live" THEN rc[e].by <= own[p].g ELSE rc[e].by < own[p].g
Reconcile(p, e, kind) ==
    /\ Current(p) /\ Settles(p, e)
    /\ IF kind = "reply" THEN sent[e] > 0
       ELSE sent[e] = 0 /\ ~\E x \in permit : x[3] = e
    /\ Commit1(p)
    /\ rc' = [rc EXCEPT ![e] = [s |-> IF kind = "reply" THEN "saved" ELSE "released",
                                by |-> rc[e].by, how |-> "evidence", who |-> own[p].g]]
    /\ released' = IF kind = "reply" THEN released
                   ELSE [released EXCEPT ![e] = released[e] + 1]
    /\ heard' = [heard EXCEPT ![e] = ""]
    /\ last' = <<"Reconcile", p, e, kind>>
    /\ UNCHANGED <<gen, permit, reply, sent>>

Next ==
    \/ \E p \in Procs : Takeover(p) \/ Crash(p) \/ Reload(p) \/ Write(p)
    \/ \E p \in Procs, e \in Effects :
          Claim(p, e) \/ Send(p, e) \/ Finish(p, e)
          \/ \E kind \in {"reply", "unsent"} : Reconcile(p, e, kind)
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ gen \in 1..MaxGen /\ tok \in 1..MaxTok
    /\ \A e \in Effects : rc[e].s \in {"none", "claimed", "saved", "released"}

\* G1. No owner below the head's generation ever commits.
Fenced == ~stale
\* G2. Two live owners never share a generation, and none exceeds the head's.
Rising == \A p, q \in Procs :
    /\ own[p].g <= gen
    /\ (p # q /\ Live(p) /\ Live(q)) => own[p].g # own[q].g
\* G3. A request leaves at most once per settlement that found it never left.
Once == \A e \in Effects : sent[e] <= released[e] + 1
\* G4. A claim of a saved hop returns the saved reply.
Answered == \A e \in Effects : (rc[e].s = "saved" /\ heard[e] # "") => heard[e] = "saved"
\* G5. Evidence settles only a hop whose claimant a takeover fenced.
Settled == \A e \in Effects : rc[e].how = "evidence" => rc[e].by < rc[e].who
\* G6. Every request that left keeps a receipt the head's owner reads.
Kept == \A e \in Effects : sent[e] > 0 =>
    /\ rc[e].s \in {"claimed", "saved"}
    /\ \A p \in Procs : own[p].g = gen => Seen(e, gen) = rc[e]

\* Witnesses: each must be violated, so the checked states reach them.
NoTakeoverSend == ~(\E e \in Effects : sent[e] > 0 /\ rc[e].s = "claimed" /\ rc[e].by < gen)
NoEvidence == ~(\E e \in Effects : rc[e].how = "evidence")
NoResend == ~(\E e \in Effects : released[e] > 0 /\ sent[e] > 0)
=============================================================================
