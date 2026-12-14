# Fuel stops in strided byte loops

A loop visits bytes 0, 4 and 8 of a ten-byte buffer. On exit its index is 12. A native
scan that returns the end of the buffer reports 10 instead. Both scans can compute the
same sum and still disagree on the next JavaScript statement.

## Bound the number of iterations rather than the final index

Count the visits that fit the current view and the visits the remaining fuel can pay for.
Use the smaller count. Advance by the original stride after each visit, including the last.
An early stop now leaves the next index available to ordinary dispatch.

The view can move or shrink across calls into JavaScript. Borrowing its bytes across a batch
requires numeric operands and a body without callbacks or allocation. For a store, check the
whole batch before writing. For a sum, preserve addition order because floating-point addition
can round differently after regrouping.

## Evidence

Three experiments used rotating buffers. Each row compares a change with its own control.
The controls differ, so the rows do not form one paired comparison.

| Change | Warm CPU before and after | Peak RSS |
| --- | ---: | ---: |
| [Numeric dispatch][access] | 109.26 to 75.45 ms | 17.25 to 20.27 MiB |
| [Strided sums][sum] | 73.28 to 59.63 ms | 20,780 KiB in both builds |
| [Batched stores and buffer reuse][store] | 61.84 to 37.53 ms | About 20.3 MiB in both builds |

The sum experiment alternated 12 pairs on one Linux core. Its native reference took 13.07 ms
but reused storage without allocation or collection. The last experiment changed two mechanisms
together, so it cannot isolate the cost of the stores.

Clamping the index in the sum experiment changed `8333` to `8317` in
[loopFuel](../../../../tests/sim/zembed.zig). All three builds returned `2484192` for 64 buffers.
That total alone could not detect an incorrect exit index.

[access]: https://github.com/wevm/zembed/commit/d3eb98282fc799071eab38ef57680b5258021f98
[sum]: https://github.com/wevm/zembed/commit/1b4991e35030a9984dc021c880d3f3b170a2af65
[store]: https://github.com/wevm/zembed/commit/314f46de3b8a1daa4e9e7dc1af8ecc1eda8bd8ef
