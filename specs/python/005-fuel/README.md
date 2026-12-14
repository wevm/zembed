# PY-005. Fuel

**Batching preserves instruction costs, the loop variable and the first failing addition.**

## Motivation

Charging one unit for an entire range would let a small request monopolize a job.

## Design

```text
sum    -> iterator position | total | remaining fuel
loop   -> complete iterations within slice -> ordinary dispatch at boundary
```

Debit source bytes before compilation and one unit before each instruction. `sum` retains its position between slices.
Integer range accumulation costs seven instructions per iteration. A string conversion loop costs nine plus the input byte count.

List comprehensions charge one extra unit per append. Dictionary builders charge for key bytes, probes, comparisons and insertions, including probes during growth.
The 2 MiB arena can fill before a collection reaches its limit of 65,536 entries.

## Laws and invariants

Fuse matching bytecode with distinct names. Integer conversion requires the original `int` builtin.
Fall back before an invalid conversion or overflow. Other bounded primitives can finish across a slice boundary but cannot exceed total fuel.

A string fold appends a list item or the result of `dict.get` with a literal default, then an optional literal.
Charge each lookup and each copied prefix. If the slice cannot cover the whole iteration, use ordinary dispatch.

The [integer batch](../../../src/python/collect.zig) accepts only pure arithmetic on the target and itself or an integer literal.
A map costs eight units. A filter costs six for a rejection and ten for an acceptance. Partial iterations use ordinary dispatch.

For `{f(x): x for x in items}`, resolve `f` after the iterable. Batch integer items only when `f` names the `str` or `repr` builtin.
Each integer costs eight instructions, its decimal bytes and the dictionary insertion.
`str` also accepts string items without conversion. `repr` returns to dispatch to quote strings.

Ranges have distinct decimal keys. Both dispatch and batches append them in order without hash probes.
Lists can repeat keys, so both paths charge the same probes and replace values in place.

## Alternatives

A closed form could hide intermediate overflow or skip a budget boundary.

## Verification

`zig build sim-python` compares single steps and batches over 512 seeds. Compare streams, status, remaining fuel and request count.

## References

[Machine](../../../src/python/root.zig) and [schedules](../../../tests/sim/python.zig)

### Prior art

[For statements](https://docs.python.org/3.13/reference/compound_stmts.html#the-for-statement) preserve the last loop binding.
