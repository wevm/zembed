# A tighter fuel limit after restore must account for prior work

A cell spends 60 units of a 100-unit budget before a checkpoint. The next host permits 70
units over the cell's lifetime. Capping the remaining 40 at 70 changes nothing. The cell
can still spend 100 units in total.

Each block represents ten units. The host subtracts the six spent blocks before it sets
the new allowance.

```text
                    spent 60              saved balance 40
                  <----------------><---------->
 original budget  [#][#][#][#][#][#][ ][ ][ ][ ]  100
 after restore    [#][#][#][#][#][#][ ][X][X][X]   70
                                     ^  -------
                               usable 10   removed 30

 cap balance only   min(40, 70)      = 40  -> total 100  WRONG
 count prior work   min(40, 70 - 60) = 10  -> total  70  OK
```

## Apply the new ceiling to the whole history

Subtract prior charges from the new ceiling, stopping at zero. Then take the smaller of
that allowance and the saved balance. The example leaves 10 units. If prior work already
exceeds the ceiling, no remaining allowance can undo it.

Grants compose differently. A tool remains available only if the saved policy and the
receiving host both allow it. Repeating the intersection can remove permissions without
recovering an earlier grant. This assumes each name still denotes the intended operation.

The SDK caps a remaining balance. The host must retain prior charges, establish the current
policy and bind the record to the correct tenant. A stale checkpoint can otherwise restore
an earlier balance even if every individual cap works correctly.

## Evidence

[Sandbox.lean](../lean/Sandbox.lean) proves intersection over any finite restore sequence
and bounds fuel plus overdraft after a cap. The [bounded model](../tla/Sandbox.tla) uses
caps 0 through 2, at most three charges, one snapshot and one effect ID. The example above
illustrates the arithmetic outside those bounds.

The [verdict table](../tla/check.tsv) requires `reset` to violate `Budget`. The original
search reached 24,354 distinct states at depth 8. The [host tests](../../../../bindings/ts/src/Runtime.test.ts)
check callback selection and denial before batch dispatch. Neither the model nor these tests
establish the integrity of a host's accounting journal.

### A smaller balance cannot substitute for a narrower grant

Consider caching authorization by tool name across restores. A new host may expose the same
name with a smaller scope. Checking only the name preserves the old decision even when the
new host refuses the pending operation. Reducing the fuel cap cannot fix a single unauthorized
dispatch that costs less than the cap.

The model isolates these mistakes. `widen` must violate `Authority` and `outside` must violate
`Scope` even if accounting remains correct. Conversely, `reset` can fail with unchanged grants.
These are planted policy errors. The checks establish no timing advantage for either placement
of an authorization cache.
