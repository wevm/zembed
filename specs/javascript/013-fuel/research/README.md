# Fuel conservation across indivisible work and allocation retries

A match costs six units. Its slice has four left, and the job has two more in reserve.
Restarting the match on each four-unit slice can prevent completion forever. Charging only
four lets the job spend the other two again.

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

The [fuel model](../../018-cells/lean/Fuel.lean) proves slice independence for finite lists
of modeled steps and positive slice sizes. The [fuel lab](../../../../tests/labs/fuel_lab.zig)
compares 47,775 cases through five steps, costs 1 to 3, budgets 0 to 6 and slices 0 to 4.
Slice zero selects unsliced execution in the lab.

Run `zig build sim` for [retryFuel](../../../../tests/sim/zembed.zig) and `zig build migration`
for cross-host charges. In the [migration experiment][record], omitting a generator poll
left 4,063 extra units. Skipping a cached match charge left 3,202 extra units with identical
text. The model assumes the interpreter supplies the right sequence of charges.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L165-L190
