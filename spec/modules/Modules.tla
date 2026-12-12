------------------------------- MODULE Modules -------------------------------
(***************************************************************************)
(* The evaluation of ES module graphs in the zembed engine      *)
(* (`src/modules.js`), after ECMA-262 16.2.1.5.3: Evaluate,             *)
(* InnerModuleEvaluation, and the async evaluation of top-level await.     *)
(*                                                                         *)
(* The world: N linked modules, each importing up to D others in order,    *)
(* over every such graph and every body. A body is "sync", "throw", which  *)
(* throws its own error, or "tla", which awaits a gate the host settles.   *)
(* The host evaluates a module up to C times, settles gates, and drains    *)
(* the job queue, in any order. Evaluate and Drain are atomic, as they     *)
(* are in the engine, so the recursive operators below follow the spec's   *)
(* algorithms step by step over one record `W` of the whole state.         *)
(*                                                                         *)
(* The log holds `m` when module m's body starts and `10 + m` when a tla   *)
(* body passes its await. Bug selects one planted defect, and check.tsv    *)
(* names the law that must catch it.                                       *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS N, D, C, Bug

Bugs == {"none", "rerun_async", "no_wait", "resolve_on_error", "drop_released",
         "fresh_promise"}

ASSUME /\ N \in 1..3 /\ D \in 0..2 /\ C \in 1..3 /\ Bug \in Bugs

Ms == 1..N
Kinds == {"sync", "throw", "tla"}
Range(s) == {s[i] : i \in DOMAIN s}
Injective(s) == \A i, j \in DOMAIN s : i # j => s[i] # s[j]
DepSeqs == {s \in UNION {[1..n -> Ms] : n \in 0..D} : Injective(s)}

VARIABLES
    deps,    \* [Ms -> Seq(Ms)] each module's requests, in order (fixed at Init)
    kind,    \* [Ms -> Kinds] each module's body (fixed at Init)
    status,  \* [[Status]]: "linked", "evaluating", "async", or "evaluated"
    dfs,     \* [[DFSIndex]]
    anc,     \* [[DFSAncestorIndex]]
    aorder,  \* [[AsyncEvaluationOrder]]: 0 unset, -1 done, else its order
    pending, \* [[PendingAsyncDependencies]]
    parents, \* [[AsyncParentModules]]
    root,    \* [[CycleRoot]], 0 before it is set
    err,     \* [[EvaluationError]]: 0 none, else the module whose error it is
    cap,     \* [[TopLevelCapability]]: 0 none, else an index into the promises
    count,   \* the realm's async evaluation counter
    started, \* whether a tla body awaits its gate
    gate,    \* each tla body's gate: "open", "ok", or "err"
    queue,   \* the job queue: <<m, 1>> resumes m's await, <<m, 2>> reacts to its body
    log,     \* what the bodies logged (history)
    pstate,  \* each promise Evaluate made: "pending", "ok", or "err"
    perr,    \* each rejected promise's error, 0 otherwise
    pmod,    \* the module each promise belongs to
    calls,   \* the promise each Evaluate call returned, in order
    callee   \* the module each Evaluate call named, in order

vars == <<deps, kind, calls, callee, status, dfs, anc, aorder, pending, parents, root, err,
          cap, count, started, gate, queue, log, pstate, perr, pmod>>

Pack == [status |-> status, dfs |-> dfs, anc |-> anc, aorder |-> aorder,
         pending |-> pending, parents |-> parents, root |-> root, err |-> err, cap |-> cap,
         count |-> count, started |-> started, gate |-> gate, queue |-> queue, log |-> log,
         pstate |-> pstate, perr |-> perr, pmod |-> pmod]

Unpack(W) == /\ status' = W.status /\ dfs' = W.dfs /\ anc' = W.anc /\ aorder' = W.aorder
             /\ pending' = W.pending /\ parents' = W.parents /\ root' = W.root
             /\ err' = W.err /\ cap' = W.cap /\ count' = W.count /\ started' = W.started
             /\ gate' = W.gate /\ queue' = W.queue /\ log' = W.log /\ pstate' = W.pstate
             /\ perr' = W.perr /\ pmod' = W.pmod

Init == /\ deps \in [Ms -> DepSeqs] /\ kind \in [Ms -> Kinds]
        /\ status = [m \in Ms |-> "linked"] /\ dfs = [m \in Ms |-> 0]
        /\ anc = [m \in Ms |-> 0] /\ aorder = [m \in Ms |-> 0]
        /\ pending = [m \in Ms |-> 0] /\ parents = [m \in Ms |-> <<>>]
        /\ root = [m \in Ms |-> 0] /\ err = [m \in Ms |-> 0] /\ cap = [m \in Ms |-> 0]
        /\ count = 0 /\ started = [m \in Ms |-> FALSE] /\ gate = [m \in Ms |-> "open"]
        /\ queue = <<>> /\ log = <<>> /\ pstate = <<>> /\ perr = <<>> /\ pmod = <<>>
        /\ calls = <<>> /\ callee = <<>>

\* Settles promise k once.
Settle(W, k, s, e) ==
    IF W.pstate[k] = "pending"
    THEN [W EXCEPT !.pstate[k] = s, !.perr[k] = e]
    ELSE W

\* A sync body runs: the record and the error it throws, 0 for none.
Run(W, m) == [w |-> [W EXCEPT !.log = Append(@, m)],
              thr |-> IF kind[m] = "throw" THEN m ELSE 0]

\* ExecuteAsyncModule (16.2.1.5.3.2): a tla body starts and awaits its gate, which queues its
\* resumption at once when the gate is already settled.
ExecAsync(W, m) ==
    LET W1 == [W EXCEPT !.log = Append(@, m), !.started[m] = TRUE]
    IN IF W1.gate[m] # "open" THEN [W1 EXCEPT !.queue = Append(@, <<m, 1>>)] ELSE W1

\* Pops the stack down to m, the root of a strongly connected component.
RECURSIVE Pop(_, _, _)
Pop(W, stk, m) ==
    LET t == stk[Len(stk)]
        W1 == [W EXCEPT !.status[t] = IF W.aorder[t] = 0 THEN "evaluated" ELSE "async",
                        !.root[t] = m]
        s1 == SubSeq(stk, 1, Len(stk) - 1)
    IN IF t = m THEN [w |-> W1, stk |-> s1] ELSE Pop(W1, s1, m)

\* InnerModuleEvaluation (16.2.1.5.3.1) and its loop over the requests. Each returns the
\* record, the stack, the next index, and the error thrown, 0 for none.
RECURSIVE Inner(_, _, _, _), Deps(_, _, _, _, _)
Inner(W, m, stk, idx) ==
    IF W.status[m] = "evaluated" \/ (W.status[m] = "async" /\ Bug # "rerun_async")
    THEN [w |-> W, stk |-> stk, idx |-> idx, thr |-> W.err[m]]
    ELSE IF W.status[m] = "evaluating" THEN [w |-> W, stk |-> stk, idx |-> idx, thr |-> 0]
    ELSE
    LET W1 == [W EXCEPT !.status[m] = "evaluating", !.dfs[m] = idx, !.anc[m] = idx,
                        !.pending[m] = 0]
        R == Deps(W1, m, 1, Append(stk, m), idx + 1)
        W2 == R.w
        async == IF Bug = "no_wait" THEN kind[m] = "tla"
                 ELSE W2.pending[m] > 0 \/ kind[m] = "tla"
        W3 == [W2 EXCEPT !.count = @ + 1, !.aorder[m] = W2.count + 1]
        A == IF async THEN [w |-> IF W3.pending[m] = 0 THEN ExecAsync(W3, m) ELSE W3, thr |-> 0]
             ELSE Run(W2, m)
        P == Pop(A.w, R.stk, m)
    IN IF R.thr # 0 THEN R
       ELSE IF A.thr # 0 THEN [w |-> A.w, stk |-> R.stk, idx |-> R.idx, thr |-> A.thr]
       ELSE IF A.w.anc[m] = A.w.dfs[m]
            THEN [w |-> P.w, stk |-> P.stk, idx |-> R.idx, thr |-> 0]
            ELSE [w |-> A.w, stk |-> R.stk, idx |-> R.idx, thr |-> 0]

Deps(W, m, i, stk, idx) ==
    IF i > Len(deps[m]) THEN [w |-> W, stk |-> stk, idx |-> idx, thr |-> 0]
    ELSE
    LET r == deps[m][i]
        R == Inner(W, r, stk, idx)
        W1 == R.w
        ev == W1.status[r] = "evaluating"
        rr == IF ev \/ W1.root[r] = 0 THEN r ELSE W1.root[r]
        W2 == IF ev /\ W1.anc[r] < W1.anc[m] THEN [W1 EXCEPT !.anc[m] = W1.anc[r]] ELSE W1
        W3 == IF W2.aorder[rr] > 0
              THEN [W2 EXCEPT !.pending[m] = @ + 1, !.parents[rr] = Append(@, m)]
              ELSE W2
    IN IF R.thr # 0 THEN R
       ELSE IF ~ev /\ W1.err[rr] # 0 THEN [R EXCEPT !.thr = W1.err[rr]]
       ELSE Deps(W3, m, i + 1, R.stk, R.idx)

\* AsyncModuleExecutionRejected (16.2.1.5.3.5) and its walk over the parents.
RECURSIVE Rejected(_, _, _), RejectAll(_, _, _)
Rejected(W, m, e) ==
    IF W.status[m] = "evaluated" THEN W
    ELSE LET W1 == [W EXCEPT !.err[m] = e, !.status[m] = "evaluated", !.aorder[m] = -1]
             W2 == IF W1.cap[m] # 0 THEN Settle(W1, W1.cap[m], "err", e) ELSE W1
         IN RejectAll(W2, W2.parents[m], e)

RejectAll(W, ps, e) ==
    IF ps = <<>> THEN W ELSE RejectAll(Rejected(W, Head(ps), e), Tail(ps), e)

\* GatherAvailableAncestors (16.2.1.5.3.3) over the parents `ps`: the record and the list.
RECURSIVE Gather(_, _, _)
Gather(W, ps, list) ==
    IF ps = <<>> THEN [w |-> W, list |-> list]
    ELSE
    LET p == Head(ps)
        failed == IF W.root[p] = 0 THEN W.err[p] # 0 ELSE W.err[W.root[p]] # 0
        skip == p \in Range(list) \/ failed
        W1 == [W EXCEPT !.pending[p] = @ - 1]
        R == IF skip THEN [w |-> W, list |-> list]
             ELSE IF W1.pending[p] # 0 THEN [w |-> W1, list |-> list]
             ELSE IF kind[p] = "tla" THEN [w |-> W1, list |-> Append(list, p)]
             ELSE Gather(W1, W1.parents[p], Append(list, p))
    IN Gather(R.w, Tail(ps), R.list)

\* The list in [[AsyncEvaluationOrder]].
RECURSIVE Sorted(_, _)
Sorted(W, s) ==
    IF s = <<>> THEN <<>>
    ELSE LET x == CHOOSE x \in Range(s) : \A y \in Range(s) : W.aorder[x] <= W.aorder[y]
         IN <<x>> \o Sorted(W, SelectSeq(s, LAMBDA y : y # x))

\* The released ancestors run in order: a tla one starts, and a sync one runs at once.
RECURSIVE RunList(_, _)
RunList(W, L) ==
    IF L = <<>> THEN W
    ELSE
    LET x == Head(L)
        R == Run(W, x)
        W2 == [R.w EXCEPT !.aorder[x] = -1, !.status[x] = "evaluated"]
        W1 == IF W.status[x] = "evaluated" THEN W
              ELSE IF kind[x] = "tla" THEN ExecAsync(W, x)
              ELSE IF R.thr # 0 THEN Rejected(R.w, x, R.thr)
              ELSE IF W2.cap[x] # 0 THEN Settle(W2, W2.cap[x], "ok", 0) ELSE W2
    IN RunList(W1, Tail(L))

\* AsyncModuleExecutionFulfilled (16.2.1.5.3.4).
Fulfilled(W, m) ==
    IF W.status[m] = "evaluated" THEN W
    ELSE LET W1 == [W EXCEPT !.aorder[m] = -1, !.status[m] = "evaluated"]
             W2 == IF W1.cap[m] # 0 THEN Settle(W1, W1.cap[m], "ok", 0) ELSE W1
             G == Gather(W2, W2.parents[m], <<>>)
             L == Sorted(G.w, G.list)
         IN RunList(G.w, IF Bug = "drop_released" /\ L # <<>> THEN Tail(L) ELSE L)

\* One job: a body passes its await, or the engine reacts to its body's promise.
Job(W, j) ==
    LET m == j[1]
    IN IF j[2] = 1
       THEN IF W.gate[m] = "ok"
            THEN [W EXCEPT !.log = Append(@, 10 + m), !.queue = Append(@, <<m, 2>>)]
            ELSE [W EXCEPT !.queue = Append(@, <<m, 2>>)]
       ELSE IF W.gate[m] = "ok" THEN Fulfilled(W, m) ELSE Rejected(W, m, m)

RECURSIVE RunJobs(_)
RunJobs(W) == IF W.queue = <<>> THEN W ELSE RunJobs(Job([W EXCEPT !.queue = Tail(@)], Head(W.queue)))

\* Marks each module the stack holds as failed with error e (16.2.1.5.3, step 10).
Fail(W, stk, e) ==
    [W EXCEPT !.status = [t \in Ms |-> IF t \in Range(stk) THEN "evaluated" ELSE @[t]],
              !.err = [t \in Ms |-> IF t \in Range(stk) THEN e ELSE @[t]]]

\* Evaluate (16.2.1.5.3): the promise of the evaluation of m's cycle root.
EvalW(W, m) ==
    LET x == IF W.status[m] \in {"async", "evaluated"} /\ W.root[m] # 0 THEN W.root[m] ELSE m
        k == Len(W.pstate) + 1
        W1 == [W EXCEPT !.pstate = Append(@, "pending"), !.perr = Append(@, 0),
                        !.pmod = Append(@, x), !.cap[x] = k]
        R == Inner(W1, x, <<>>, 0)
        W2 == IF R.thr # 0
              THEN IF Bug = "resolve_on_error" THEN Settle(Fail(R.w, R.stk, R.thr), k, "ok", 0)
                   ELSE Settle(Fail(R.w, R.stk, R.thr), k, "err", R.thr)
              ELSE IF R.w.aorder[x] <= 0 THEN Settle(R.w, k, "ok", 0) ELSE R.w
    IN IF W.cap[x] # 0 /\ Bug # "fresh_promise" THEN [w |-> W, k |-> W.cap[x]]
       ELSE [w |-> W2, k |-> k]

\* The host evaluates module m.
Evaluate(m) ==
    /\ Len(calls) < C
    /\ LET E == EvalW(Pack, m)
       IN /\ Unpack(E.w)
          /\ calls' = Append(calls, E.k) /\ callee' = Append(callee, m)
    /\ UNCHANGED <<deps, kind>>

\* The host settles a tla body's gate. A body that awaits it resumes in a job.
Gate(m, s) ==
    /\ kind[m] = "tla" /\ gate[m] = "open"
    /\ gate' = [gate EXCEPT ![m] = s]
    /\ queue' = IF started[m] THEN Append(queue, <<m, 1>>) ELSE queue
    /\ UNCHANGED <<deps, kind, calls, callee, status, dfs, anc, aorder, pending, parents, root,
                   err, cap, count, started, log, pstate, perr, pmod>>

\* The host runs the job queue until it is empty.
Drain ==
    /\ queue # <<>>
    /\ Unpack(RunJobs(Pack))
    /\ UNCHANGED <<deps, kind, calls, callee>>

Rest == UNCHANGED vars

Next == \/ \E m \in Ms : Evaluate(m) \/ Gate(m, "ok") \/ Gate(m, "err")
        \/ Drain \/ Rest

Spec == Init /\ [][Next]_vars /\ WF_vars(Drain)

TypeOK == /\ deps \in [Ms -> DepSeqs] /\ kind \in [Ms -> Kinds]
          /\ status \in [Ms -> {"linked", "evaluating", "async", "evaluated"}]
          /\ err \in [Ms -> 0..N] /\ cap \in [Ms -> 0..C] /\ gate \in [Ms -> {"open", "ok", "err"}]
          /\ Len(pstate) <= C /\ Len(calls) <= C /\ Len(callee) = Len(calls)

\* Static reachability over the requests.
RECURSIVE ReachFrom(_, _)
ReachFrom(S, n) ==
    IF n = 0 THEN S
    ELSE ReachFrom(S \cup UNION {Range(deps[x]) : x \in S}, n - 1)
Reach(m) == ReachFrom({m}, N)
Cyclic(m, d) == d \in Reach(m) /\ m \in Reach(d)
\* The log entry that shows d's body completed, for a body that can complete.
Done(d) == IF kind[d] = "tla" THEN 10 + d ELSE d

\* M1. A module's body runs at most once.
RunsOnce == \A i, j \in DOMAIN log : i # j => log[i] # log[j]

\* M2. A body starts only after each module it imports outside its cycle completed.
DepsFirst ==
    \A i \in DOMAIN log : log[i] \in Ms =>
        \A d \in Range(deps[log[i]]) :
            \/ Cyclic(log[i], d)
            \/ kind[d] # "throw" /\ \E j \in 1..(i - 1) : log[j] = Done(d)

\* M3. An evaluation promise fulfills only once every module its root reaches completed, and
\* rejects only with the error of a module its root reaches that failed.
Failed(d) == /\ d \in Range(log)
             /\ \/ kind[d] = "throw"
                \/ kind[d] = "tla" /\ gate[d] = "err"
SettlesRight ==
    \A k \in DOMAIN pstate :
        /\ pstate[k] = "ok" =>
             \A d \in Reach(pmod[k]) : kind[d] # "throw" /\ Done(d) \in Range(log)
        /\ pstate[k] = "err" => perr[k] \in Reach(pmod[k]) /\ Failed(perr[k])

\* M4. Once every gate is settled, every evaluation promise settles.
AllGates == \A m \in Ms : kind[m] = "tla" => gate[m] # "open"
Settled(k) == k <= Len(pstate) /\ pstate[k] # "pending"
EverySettles == \A k \in 1..C : (k <= Len(pstate) /\ AllGates) ~> Settled(k)

\* M5. Evaluating a module again returns the promise its first evaluation returned.
OnePromise == \A i, j \in DOMAIN calls : callee[i] = callee[j] => calls[i] = calls[j]

\* Witnesses: each must be violated, which shows the design configs reach the case.
WitnessReleased == ~(\E i, j \in DOMAIN log : i < j /\ log[i] > 10 /\ log[j] \in Ms)
WitnessStickyError ==
    ~(\E k, l \in DOMAIN pstate : k < l /\ pstate[k] = "err" /\ pstate[l] = "err"
                                 /\ perr[k] = perr[l] /\ pmod[k] # pmod[l])
WitnessCycle == ~(\E k \in DOMAIN pstate : pstate[k] = "ok" /\
                    \E d \in Ms : d # pmod[k] /\ Cyclic(pmod[k], d))
=============================================================================
