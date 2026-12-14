# PY-011. Portable Python checkpoints

**One checkpoint resumes one straight-line Python frame at its next instruction or pending file call.**

## Motivation

Repeating the prefix can duplicate output and writes. Native pointers cannot survive a process
change. A new host needs the live values, file aliases and exact pending request.

## Design

The codec accepts up to 4,096 UTF-8 source bytes and 512 instructions. Admission checks the
whole program before execution. It supports signed 64-bit addition, subtraction, multiplication,
unary signs, strings, assignment and scalar `print`. The isolated entry rejects all host calls.

File mode adds `open` with static paths and modes `r`, `w` and `a`, `with`, whole reads and
static text writes. Read replies hold up to 4,096 UTF-8 bytes. The layout limits the stack and
names to 64 entries each and files to 16. Imports, branches, loops and functions fail admission.

The image holds at most 12,288 bytes. Integers use little-endian order and each text field
starts with a `u16` byte count. The digest covers all bytes after the digest itself.

```text
ZPY00001 | SHA-256 | rights | invocation binding | step ceiling | phase | pc
source | stdout | stderr
live only: read snapshots | pending path and data | dynamic stack values | dynamic globals
```

Restore compiles the source without executing it. A shape pass derives slot types, file identity,
context depth and request numbers. Only integers and read text need dynamic value bytes.
An advance executes one instruction or accepts one receipt. Failure to fit leaves the input intact.

`inspectFiles` rejects isolated and malformed images. It returns the source, policy, committed
steps, exit flag and optional request. All slices borrow the image until mutation. `validFiles`
requires the exact policy and exit flag, with at least as many paid steps as committed steps.

Only reachable, open handles retain unread bytes. Before publishing a wait, the codec reserves
space within the image limit for the largest legal settlement. A read requires 4,096 bytes
after removal of the pending arguments. A host supplies the full image buffer on advance.

Older `ZPY00001` waits can lack that space. An oversized settlement leaves the old wait
intact. The host must retain the receipt and report the limit without another dispatch.

The step ceiling differs from the volatile machine's byte fuel. Each instruction costs one
step, including a local permission refusal. Each host reply costs another step. Recompilation
costs no guest steps. The host enforces the ceiling across lost reservations too.

## Laws and invariants

- **Reservations.** The host charges before each advance. A lost reservation can raise the charge above the instruction count. The file ceiling also counts settlements.
- **Authority.** The host authenticates the image and binds tenant, workspace, job, invocation, source and revision. The digest alone detects damage. Rights and ceilings can only shrink.
- **Ownership.** The host fences stale writers and never forks an outstanding effect. It journals the intent before dispatch and authorizes dispatch at most once.
- **Settlement.** A pending step requires the same binding, ID, operation, path and data. A lost outcome requires `uncertain`, which exits with code 1. No restore dispatches a request.

## Alternatives

Serializing the arena would preserve addresses specific to one machine. A typed image costs a
compile and a shape pass per step but avoids executing prior instructions or trusting saved pointers.

## Verification

The [portable runner](../../../tests/python/portable.zig) compares lost reservations with direct
advances. The [receipt runner](../../../tests/python/receipts.zig) checks narrowing, stale replies,
slice ownership, settlement space and exact charges. The [benchmark](../../../bench/python/waits.md)
measures a fresh process that resumes a read after the host removes the source file.

The [transfer test](../../../tests/python/transfer.ts) compares aliases and Unicode write counts
with CPython. It kills the writer or the checkpoint owner after a distinct prefix append.
Each replacement owner reads the checkpoint and journal from disk.

| Last durable record | Replacement action |
| --- | --- |
| Intent without dispatch authorization | Authorize and dispatch once |
| Authorization without receipt, before or after the append | Settle as `uncertain` without another append |
| Receipt before delivery | Deliver the stored result |
| Checkpoint after delivery, even before journal cleanup | Continue at the next instruction |

The cuts cover process death at flushed boundaries. They exclude torn writes, power loss
and concurrent owners.

```sh
# Run the native checks and the Wasm file transfer from the repository root.
zig build test:python:restore
```

The [delivery model](../009-delivery/) covers request IDs and reply acceptance. It does not
model the codec, the host journal or its ownership protocol.

## References

The [codec](../../../src/python/continuation.zig) uses the [layout pass](../../../src/python/layout.zig)
and the [Python machine](../../../src/python/root.zig).

### Prior art

The [Python text stream contract](https://docs.python.org/3.13/library/io.html#io.TextIOBase.write)
counts characters rather than bytes in a successful write.
