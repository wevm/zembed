-------------------------------- MODULE Jobs --------------------------------
(***************************************************************************)
(* Promises and the job queue of the zembed engine              *)
(* (`src/promise.zig`). A promise settles once. A reaction registered   *)
(* on a pending promise waits on it, and its promise's settlement queues   *)
(* it. A reaction registered on a settled promise is queued at once. A     *)
(* checkpoint runs the queued jobs in the order they were queued, each     *)
(* with the handler for its promise's state.                               *)
(*                                                                         *)
(* The world: script code registers up to R reactions on N promises and    *)
(* resolves or rejects them, and the host runs a checkpoint between        *)
(* scripts (`js.runJobs`), with no frame on the stack. Bug selects one     *)
(* planted defect, and check.tsv names the law that must catch it.         *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS N, R, Bug

Bugs == {"none", "settle_twice", "wrong_handler", "lifo", "drop_last", "stuck_queue"}

ASSUME /\ N \in 1..3 /\ R \in 1..5 /\ Bug \in Bugs

Ps == 1..N
Rs == 1..R
States == {"pending", "fulfilled", "rejected"}

Range(s) == {s[i] : i \in DOMAIN s}
Reverse(s) == [i \in 1..Len(s) |-> s[Len(s) - i + 1]]

VARIABLES
    state,   \* [Ps -> States]
    regs,    \* [Ps -> Seq(Rs)] the reactions waiting on each pending promise, in order
    owner,   \* [Rs -> 0..N] the promise of each reaction, 0 before it is registered
    next,    \* the next reaction's number
    queue,   \* the queued jobs, oldest first
    ran,     \* the reactions that ran, in order (history)
    handler, \* [Rs -> {"none", "f", "r"}] which handler each reaction ran (history)
    enq      \* the reactions in the order they were queued (history)

vars == <<state, regs, owner, next, queue, ran, handler, enq>>

Init == /\ state = [p \in Ps |-> "pending"] /\ regs = [p \in Ps |-> <<>>]
        /\ owner = [r \in Rs |-> 0] /\ next = 1 /\ queue = <<>> /\ ran = <<>>
        /\ handler = [r \in Rs |-> "none"] /\ enq = <<>>

\* `p.then(f, r)`: waits on a pending promise, and is queued at once on a settled one.
Then(p) ==
    /\ next <= R
    /\ owner' = [owner EXCEPT ![next] = p] /\ next' = next + 1
    /\ IF state[p] = "pending"
       THEN /\ regs' = [regs EXCEPT ![p] = Append(@, next)] /\ UNCHANGED <<queue, enq>>
       ELSE /\ queue' = Append(queue, next) /\ enq' = Append(enq, next) /\ UNCHANGED regs
    /\ UNCHANGED <<state, ran, handler>>

\* J1, J3, J4: a pending promise settles and queues its reactions in the order they waited.
Settle(p, s) ==
    /\ state[p] = "pending" \/ Bug = "settle_twice"
    /\ state' = [state EXCEPT ![p] = s]
    /\ LET w == regs[p]
           queued == CASE Bug = "lifo" -> Reverse(w)
                       [] Bug = "drop_last" /\ w # <<>> -> SubSeq(w, 1, Len(w) - 1)
                       [] OTHER -> w
       IN /\ queue' = queue \o queued /\ enq' = enq \o w
    /\ regs' = [regs EXCEPT ![p] = <<>>]
    /\ UNCHANGED <<owner, next, ran, handler>>

Resolve(p) == Settle(p, "fulfilled")
Reject(p) == Settle(p, "rejected")

\* J2: a checkpoint runs every queued job, oldest first, with its promise's handler.
Drain ==
    /\ queue # <<>>
    /\ Bug # "stuck_queue" \/ Len(queue) > 1
    /\ ran' = ran \o queue /\ queue' = <<>>
    /\ handler' = [r \in Rs |->
                     IF r \in Range(queue)
                     THEN IF (state[owner[r]] = "fulfilled") # (Bug = "wrong_handler")
                          THEN "f" ELSE "r"
                     ELSE handler[r]]
    /\ UNCHANGED <<state, regs, owner, next, enq>>

\* Nothing more happens.
Rest == UNCHANGED vars

Next == \/ \E p \in Ps : Then(p) \/ Resolve(p) \/ Reject(p)
        \/ Drain \/ Rest

\* The host runs a checkpoint after each script.
Spec == Init /\ [][Next]_vars /\ WF_vars(Drain)

TypeOK == /\ state \in [Ps -> States] /\ regs \in [Ps -> Seq(Rs)]
          /\ owner \in [Rs -> 0..N] /\ next \in 1..(R + 1) /\ queue \in Seq(Rs)
          /\ ran \in Seq(Rs) /\ handler \in [Rs -> {"none", "f", "r"}] /\ enq \in Seq(Rs)

\* J1. A promise settles at most once.
SettlesOnce == [][\A p \in Ps : state[p] # "pending" => state'[p] = state[p]]_vars

\* J2. A reaction runs at most once, only after its promise settled, and with the handler for
\* the state it settled in.
RunsOnceAfterSettle ==
    /\ \A i, j \in DOMAIN ran : i # j => ran[i] # ran[j]
    /\ \A r \in Range(ran) : /\ state[owner[r]] # "pending"
                             /\ handler[r] = IF state[owner[r]] = "fulfilled" THEN "f" ELSE "r"

\* J3. Jobs run in the order they were queued, and a promise queues its reactions in the
\* order they were registered.
InOrder == ran \o queue = enq

\* J4. No reaction of a settled promise is lost: it ran or is queued.
NoLostReaction ==
    \A r \in Rs : owner[r] # 0 /\ state[owner[r]] # "pending" => r \in Range(ran \o queue)

\* J5. Every reaction of a settled promise runs.
EveryReactionRuns ==
    \A r \in Rs : (owner[r] # 0 /\ state[owner[r]] # "pending") ~> r \in Range(ran)

\* Witnesses: each must be violated, which shows the design configs reach the case.
WitnessLateThen == ~(\E r \in Rs : owner[r] # 0 /\ r \in Range(enq) /\ \A i \in DOMAIN enq :
                       enq[i] = r => i > 1 /\ owner[enq[i - 1]] # owner[r])
WitnessBothHandlers == ~(\E a, b \in Rs : handler[a] = "f" /\ handler[b] = "r")
=============================================================================
