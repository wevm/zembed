# PY-003. Values

**Each invocation owns its values and their backing storage.**

## Motivation

Native calls and guest frames must agree on object lifetimes across file waits.

## Design

```text
value = tag | scalar or borrowed slice or reference
arena = source | decoded strings | containers | file state
```

Scalars include `None`, booleans, signed 64-bit integers and binary64 floats. Strings count Unicode scalars.
Whitespace and case operations cover ASCII. Dictionaries use string keys. Ranges keep three integers.

## Laws and invariants

The arena holds at most 2 MiB. A fresh invocation resets all live prefixes. No guest value may reference a prior invocation.

## Alternatives

Arbitrary precision would require a separate allocation and fuel policy. Integer overflow raises `OverflowError` instead.

## Verification

[Slice schedules](../../../tests/sim/python.zig) exercise negative steps, empty ranges and overflow during addition.

## References

[Values](../../../src/python/value.zig) and [operations](../../../src/python/ops.zig)

### Prior art

[Sequence types](https://docs.python.org/3.13/library/stdtypes.html#ranges) define range endpoints independently of materialization.
