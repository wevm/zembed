# PY-007. Effects

**Only the host can resolve file requests or deliver stream bytes.**

## Motivation

A suspended request must retain its arguments and resume at the original call site.

## Design

```text
open(r) -> read snapshot -> file cursor
open(w) -> truncate      -> append each write
open(a) -> append empty  -> append each write
```

Paths use the caller's workspace. File reads and individual writes stop at 64 KiB. Each output stream holds 64 KiB.
The kernel adapter advances by the accepted byte count after each partial stream write.

## Laws and invariants

The host must confine paths and apply grants before dispatch. `denied` raises `PermissionError`.
An uncertain result terminates the invocation without another attempt. Successful earlier writes persist after later errors.

## Alternatives

The snapshot differs from live descriptors. Replacement and subsequent writes are separate commits. No seek, binary file or descriptor handoff contract applies.

## Verification

[Kernel cases](../../../tests/python/jobs.zig) exercise a three-byte pipe, denial and cancellation. [Crash cases](../../../tests/python/run.ts) cut delivery before acknowledgement.

## References

[Job driver](../../../src/python/job.zig) and [delivery](../009-delivery/README.md)

### Prior art

[Open modes](https://docs.python.org/3.13/library/functions.html#open) distinguish truncation from append.
