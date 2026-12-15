# The same replies can cause different edits

**A checkpoint needs the delivery order and the next position.** Matching by call ID
prevents delivery to the wrong waiter. It does not determine which waiting promise wins.

```text
IDs 1=A, 2=B, 3=C       delivery CBA       edit = winner/order/input

                       save | resume        proposed edit on call 4
                  delivered | pending       keep order    sort pending
cursor 0                    | C B A         C/CBA/ABC     A/ABC/ABC
cursor 1                  C | B A           C/CBA/ABC     C/CAB/ABC
cursor 2                C B | A             C/CBA/ABC     C/CBA/ABC
                            ^
                 kill after SQLite commit, switch native <-> Wasm
```

Take three calls and record distinct outcomes. A driver can observe the third completion
first. After transfer, sorting by ID preserves the set of outcomes but changes the order
the guest observes. A race can choose a different file edit without any duplicate dispatch.

## Compare the next effect with uninterrupted execution

Run [the delivery probe](../../../005-store/dst/order.ts) with the [host builds](../../README.md#verification).
Keep a reference cell on the original host. Kill the transferring driver after SQLite saves
the snapshot, replies and delivery position. Resume on the other host without issuing old calls.

Six permutations, three positions and two migration directions give 36 histories. Preserving
the order reproduced every next edit. Sorting the undelivered suffix changed 16 proposals
and eight race winners. Checking the winner alone misses half the differences.

The test covers recorded replies and a single transfer. A live provider with an unknown
outcome gives the replacement driver nothing to deliver. Reconcile that effect first.
The [pipe case](../../../001-execution/research/evidence/short-writes.md) adds another cursor for partially accepted bytes.
