# PY-004. Frames

**Name resolution covers the whole function before its first instruction.**

## Motivation

A read before a local assignment must not select a global of the same name.

## Design

```text
function -> instruction index -> defining module
frame    -> return PC | stack base | handlers | files | local names
```

The compiler marks local loads after it collects parameters and assignment targets.
Other loads consult module bindings before builtins. A call binds positional arguments in a fresh frame.

The first iterable runs in the enclosing scope. A comprehension frame then shadows all its targets, including those in later clauses.
Only comprehension frames search enclosing locals. Calls cannot read targets through the caller.

## Laws and invariants

An absent local raises `UnboundLocalError`. The machine holds 64 frames, 128 names per namespace and 1,024 operands.
All modules share 16,384 instructions.

## Alternatives

Dynamic fallback would expose an outer value before assignment. Native recursion would tie suspension to a host stack.

## Verification

The [differential corpus](../../../tests/python/run.ts) compares exception classes for a shadowed global.
It also checks target isolation after an exception and file request order across filters, keys and values.

## References

[Instructions](../../../src/python/code.zig) and [execution](../../../src/python/root.zig)

### Prior art

[Name resolution](https://docs.python.org/3.13/reference/executionmodel.html#resolution-of-names) defines block-wide local binding.
[Displays](https://docs.python.org/3.13/reference/expressions.html#displays-for-lists-sets-and-dictionaries) define comprehension scope and evaluation order.
