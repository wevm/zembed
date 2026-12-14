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
advances. The [receipt runner](../../../tests/python/receipts.zig) checks narrowing and stale replies.
The [transfer test](../../../tests/python/transfer.ts) creates a fresh Wasm instance per step and
compares file aliases and Unicode write counts with CPython. It kills a writer after the append.

```sh
# Run the native checks and the Wasm file transfer from the repository root.
zig run --dep py -Mroot=tests/python/portable.zig -Mpy=src/python/continuation.zig > /dev/null
zig run --dep py -Mroot=tests/python/receipts.zig -Mpy=src/python/continuation.zig
zig build-exe -target wasm32-freestanding -fno-entry -rdynamic -OReleaseSmall --stack 524288 \
  --dep py -Mroot=tests/python/transfer.zig -Mpy=src/python/continuation.zig -femit-bin=zig-out/transfer.wasm
node tests/python/transfer.ts zig-out/transfer.wasm
```

The [delivery model](../009-delivery/) covers request IDs and reply acceptance. It does not
model the codec, the host journal or its ownership protocol.

## References

The [codec](../../../src/python/continuation.zig) uses the [layout pass](../../../src/python/layout.zig)
and the [Python machine](../../../src/python/root.zig).

### Prior art

The [Python text stream contract](https://docs.python.org/3.13/library/io.html#io.TextIOBase.write)
counts characters rather than bytes in a successful write.
