# Fuel and rounding constraints on closed-form loop sums

A closed-form sum can return the right answer for a complete loop and still fail when a
host pauses the loop. If a slice pays for the loop test but falls short of the next back
edge, a formula for the entire sum advances the counter too far.

The engine divides the available fuel by the cost of one iteration and rounds down. It folds
at most that many iterations, writes the ordinary frame slots and returns to the loop test.
The interpreter handles any partial iteration.

Short slices leave little work to fold. Arithmetic restricts the batch further: each original
addition can round, whereas a formula may round only once. An exactly representable final
sum alone cannot justify the substitution.

## Evidence

The [Lean model](../../018-cells/lean/Execution.lean) proves the fuel calculation for any
natural trip count and fuel budget at a fixed positive cost per iteration. It assumes the
decoder supplies the correct cost and count. The proof does not cover floating-point rounding.

In [16 paired runs][fold] against `8792526`, 20 numeric cells took 8.069 then 0.824 ms CPU.
Summing 1 through 500,000 returned `125000250000`. Node agreed on 3,300 additional inputs.
The same change also optimized byte and JSON array sums. The timing covers the combination.

Compare the [loop interpreter](../../../../src/loop.zig) with ordinary execution across slice
sizes. Check the result and remaining fuel. The simulation caught one extra term. The
JavaScript differential cases caught a lost negative zero.

[fold]: https://github.com/wevm/zembed/commit/e4d37e887d5171c61dc8a7ae368c3317803cc5ac
