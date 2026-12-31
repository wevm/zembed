# Fuel and rounding constraints on closed-form loop sums

A closed-form sum can return the right answer for a complete loop and still fail when a
host pauses the loop. If a slice pays for the loop test but falls short of the next back
edge, a formula for the entire sum advances the counter too far.

The engine divides the available fuel by the cost of one iteration and rounds down. It folds
at most that many iterations, writes the ordinary frame slots and returns to the loop test.
The interpreter handles any partial iteration.

In this example, each test and back edge costs one unit. Five units cover two trips and
the third test, not the third back edge.

```text
Loop: while i < 6, add i to sum and increment i
Cost per trip: 1 test + 1 back edge = 2 fuel units

Fuel     [test | back] [test | back] [test |     ]
Term           1             2             3
         <------ formula covers ----> <--- ordinary bytecode

At entry          i = 1    sum = 0        fuel = 5
After the fold    i = 3    sum = 1 + 2    fuel = 1
                  ^
                  Resume at the test, not after term 3.
```

Short slices leave little work to fold. Arithmetic restricts the batch further: each original
addition can round, whereas a formula may round only once. An exactly representable final
sum alone cannot justify the substitution.

## Evidence

Start at 2⁵³ and add one twice. Each addition lands halfway between representable numbers
and rounds back to 2⁵³. A single addition of two reaches the next representable number.
Node 26.13.1 and native Zembed `4bb5d02` returned `9007199254740992` for the loop and
`9007199254740994` for the shortcut. Both integers fit exactly.

This example rejects a guard that tests only the final result. A separate control can keep
all sums small and stop one unit short of the back edge. That rejects an implementation
that rounds the funded iteration count up even when every arithmetic step is exact.

The [Lean model](../../018-cells/lean/Execution.lean) proves the fuel calculation for any
natural trip count and fuel budget at a fixed positive cost per iteration. It assumes the
decoder supplies the correct cost and count. The proof does not cover floating-point rounding.

In [16 paired runs][fold] against `8792526`, 20 numeric cells took 8.069 then 0.824 ms CPU.
Summing 1 through 500,000 returned `125000250000`. Node agreed on 3,300 additional inputs.
The same change also optimized byte and JSON array sums. The timing covers the combination.

Compare the [loop interpreter](https://github.com/wevm/zembed/blob/v0.46.1/src/loop.zig) with ordinary execution across slice
sizes. Check the result and remaining fuel. The simulation caught one extra term. The
JavaScript differential cases caught a lost negative zero.

[fold]: https://github.com/wevm/zembed/commit/e4d37e887d5171c61dc8a7ae368c3317803cc5ac
