# A fast loop must stop at the same instruction

**Optimize only whole iterations whose arithmetic stays exact.** A closed-form sum can
change rounding even when the final value fits. It can also spend fuel that belongs to
an iteration the host has not authorized yet.

Treat the fuel limit as part of the result. Fold only the iterations that fit and return to
the original test. The regular interpreter handles a stop inside the body. At a pause only
the ordinary frame slots survive. No snapshot needs a pointer into an optimized loop.

This limits the speedup on short slices. It also keeps one resume path across native and
Wasm. Reject a fold if intermediate additions could round differently, even when a large
unsliced example passes.

## Evidence

In [16 paired runs][fold] against `8792526`, 20 numeric cells took 8.069 then 0.824 ms CPU.
Summing 1 through 500,000 returned `125000250000`. Node agreed on 3,300 additional inputs.
The same change also optimized byte and JSON array sums. The timing covers the combination.

Compare the [loop interpreter](../../../../src/loop.zig) with ordinary execution across slice
sizes. Check the result and remaining fuel. The simulation caught one extra term. The
JavaScript differential cases caught a lost negative zero.

[fold]: https://github.com/wevm/zembed/commit/e4d37e887d5171c61dc8a7ae368c3317803cc5ac
