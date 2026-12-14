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

`sys.stdin` and each readable file expose one shared cursor to `for`, `next`, `list`, `read`,
`readline` and `readlines`. Separate opens start at offset zero. Files translate CRLF and CR to LF.
Unix stdin retains CR. Line reads include the LF unless the last line lacks one.

Sizes count Unicode scalars. A positive `readlines` hint stops after the first line that takes
the cumulative character count above the hint. Each byte costs one fuel unit. Materializing a
list also costs one unit per line and stops at 65,536 entries or the arena limit.

`input(prompt)` prints the prompt before it reads stdin. It removes one trailing LF and raises
`EOFError` at end of input. `next` returns its default or raises `StopIteration` there.
The [portable subset](../011-continuations/) still admits only whole file reads.

## Laws and invariants

The host must confine paths and apply grants before dispatch. `denied` raises `PermissionError`.
An uncertain result terminates the invocation without another attempt. Successful earlier writes persist after later errors.

## Alternatives

The snapshot differs from live descriptors. Replacement and subsequent writes are separate commits. No seek, binary file or descriptor handoff contract applies.

## Verification

[Kernel cases](../../../tests/python/jobs.zig) exercise a three-byte pipe, denial and cancellation. [Crash cases](../../../tests/python/run.ts) cut delivery before acknowledgement.

The [simulation](../../../tests/sim/python.zig) compares single instructions with variable slices.
An integer reduction can advance the cursor only after conversion and addition succeed.
The slow path handles overflow, invalid lines and a local binding that shadows `int`.

## References

[Job driver](../../../src/python/job.zig) and [delivery](../009-delivery/README.md)

### Prior art

[Open modes](https://docs.python.org/3.13/library/functions.html#open) distinguish truncation from append.
The [text stream API](https://docs.python.org/3.13/library/io.html#io.IOBase.readlines) defines line hints and iteration.
