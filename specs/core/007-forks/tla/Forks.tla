------------------------------- MODULE Forks -------------------------------
EXTENDS Naturals
CONSTANT Bug
VARIABLES parent, revision, branch, review, allowed, result
vars == <<parent, revision, branch, review, allowed, result>>

\* Fork at revision one. The branch has already written X.
Init == /\ parent = "A" /\ revision = 1
        /\ branch = "X" /\ review = "none"
        /\ allowed = TRUE /\ result = "pending"

Freeze == /\ result = "pending" /\ review = "none"
          /\ review' = branch
          /\ UNCHANGED <<parent, revision, branch, allowed, result>>

Edit == /\ result = "pending" /\ review # "none" /\ branch = "X"
        /\ branch' = "Y"
        /\ UNCHANGED <<parent, revision, review, allowed, result>>

Write == /\ result = "pending" /\ revision < 3
         /\ parent' = IF parent = "A" THEN "B" ELSE "A"
         /\ revision' = revision + 1
         /\ UNCHANGED <<branch, review, allowed, result>>

Revoke == /\ result = "pending" /\ allowed
          /\ allowed' = FALSE
          /\ UNCHANGED <<parent, revision, branch, review, result>>

Apply == /\ result = "pending" /\ review # "none"
         /\ result' = IF (IF Bug = "aba" THEN parent # "A" ELSE revision # 1)
                         THEN "conflict"
                         ELSE IF ~allowed /\ Bug # "rights" THEN "denied" ELSE "publish"
         /\ parent' = IF result' = "publish"
                         THEN IF Bug = "live" THEN branch ELSE review
                         ELSE parent
         /\ revision' = IF result' = "publish" THEN revision + 1 ELSE revision
         /\ UNCHANGED <<branch, review, allowed>>

Rest == result # "pending" /\ UNCHANGED vars
Next == Freeze \/ Edit \/ Write \/ Revoke \/ Apply \/ Rest
Spec == Init /\ [][Next]_vars

TypeOK == /\ parent \in {"A", "B", "X", "Y"} /\ revision \in 1..4
          /\ branch \in {"X", "Y"} /\ review \in {"none", "X"}
          /\ allowed \in BOOLEAN /\ result \in {"pending", "publish", "conflict", "denied"}

\* Count parent writes independently of publication, even under a mutation.
Writes == revision - (IF result = "publish" THEN 2 ELSE 1)
Old == IF Writes = 1 THEN "B" ELSE "A"
Fresh == (result # "pending" /\ Writes # 0) => (result = "conflict" /\ parent = Old)
Rights == (result # "pending" /\ Writes = 0 /\ ~allowed) => (result = "denied" /\ parent = Old)
Frozen == (result # "pending" /\ Writes = 0 /\ allowed) => (result = "publish" /\ parent = "X")

NoABA == ~(result = "conflict" /\ revision = 3 /\ ~allowed /\ parent = "A")
NoDenial == result # "denied"
NoLaterEdit == ~(result = "publish" /\ branch = "Y" /\ parent = "X")
=============================================================================
