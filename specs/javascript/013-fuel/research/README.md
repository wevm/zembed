# Fuel conservation across indivisible work and allocation retries

A match costs six units. Its slice has four left, and the job has two more in reserve.
Restarting the match on each four-unit slice can prevent completion forever. Charging only
four lets the job spend the other two again.

The call starts with one extra unit for its poll, which the engine must
refund along with the match charge if allocation fails on the first try.

```text
Instruction attempt                  Slice    Reserve    Native charges
                                       |         |              |
Save counters before the call          5         2              0
    |  poll costs 1                    4         2              0
    |  match costs 6                   0         0              6
    v
Allocation fails, collect and retry
    |
    +-- refund only the poll           1         0              6
    |       next poll spends 1 --> no fuel for match --> RangeError
    |
    +-- restore all counters           5         2              0
            poll and match again       0         0              6
            allocation succeeds --> result, one net charge of 7 units
```

## Separate the scheduling interval from the budget

An indivisible operation can spend the remainder of the slice and borrow the difference
from the reserve. That keeps the total charge at six. It also means a slice does not impose
a hard deadline on a running match.

Stopping inside a match would tighten that interval but require the checkpoint to carry
the matcher's backtracking state. The tradeoff changes if one indivisible operation dominates
the time between opportunities to yield.

Collection exposes a second distinction. A retry repeats an attempt, not the logical work.
Restoring only the instruction's poll charge leaves the match debit in place. The engine
must restore the pre-attempt counters together, including the amount borrowed.

## Evidence

The predecessor simulation expected a pause whenever total work exceeded several slices.
Seed 1957 computed `3n ** 524300n`. One indivisible operation spent 6,829,343 units without
a pause under a slice of one. A large fuel charge need not cross a single polling point.

Raising the tolerated overshoot would only move the counterexample. The operation can spend
the entire remaining budget. The simulation instead subtracted indivisible charges when
testing for pauses, while retaining them in the total bill. A retry must restore both counts
(`c4c08d96`, `DECISIONS.md`, lines 793–801). Seed numbers refer to that corpus revision.

The [fuel model](../../018-cells/lean/Fuel.lean) proves slice independence for finite lists
of modeled steps and positive slice sizes. The [fuel lab](https://github.com/wevm/zembed/blob/v0.46.1/tests/labs/fuel_lab.zig)
compares 47,775 cases through five steps, costs 1 to 3, budgets 0 to 6 and slices 0 to 4.
Slice zero selects unsliced execution in the lab.

Run `zig build sim` for [retryFuel](https://github.com/wevm/zembed/blob/v0.46.1/tests/sim/zembed.zig) and `zig build migration`
for cross-host charges. In the [migration experiment][record], omitting a generator poll
left 4,063 extra units. Skipping a cached match charge left 3,202 extra units with identical
text. The model assumes the interpreter supplies the right sequence of charges.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L165-L190
