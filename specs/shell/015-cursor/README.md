# SH-015. Write acknowledgments

**A write resumes at the acknowledged byte count.**

## Motivation

The reader can drain the pipe before the writer learns how much the pipe accepted.

## Design

The [partial write example](../000-overview/research/README.md) separates the count from pipe
occupancy. The host saves the cursor, pipe and pending count together. Only the acknowledgment
calls [`advance`](../../../src/utils/cursor.zig). The cursor cannot recover an unknown count.

## Laws and invariants

jxom approved W1–W3 on 14 December 2026.

- **W1. The cursor never skips a byte.** Inv `NoSkip`. Mutation `spec:whole`, `code:whole`. Test `example:utils`.
- **W2. The cursor never repeats a byte.** Inv `NoRepeat`. Mutation `spec:restart`, `code:restart`. Test `example:utils`.
- **W3. Only positive counts within the suffix advance.** Inv `ValidCounts`. Mutation `spec:strict`, `code:strict`. Test `example:utils`.

## Alternatives

Inferring a count from an empty pipe duplicates a byte after a drain. A pending count avoids that ambiguity.

## Verification

[Cursor](tla/Cursor.tla) numbers bytes from one. The reader drains one byte at a time, before
or after acknowledgment. A crash suspends both endpoints once. A witness requires a crash
after the first drain with a count still due and a full delivery after resume.

The [lab](../../../tests/labs/cursor_lab.zig) walks each edge and seeded paths. It checks
invalid counts and offsets beside the graph, including sums beyond the `u32` limit.
The model assumes a fixed endpoint and does not cover reader exit or redirection.

## References

[Utility stream](../../../src/utils/stream.zig) and [pipeline example](../../../examples/utils.zig).

### Prior art

[POSIX write](https://pubs.opengroup.org/onlinepubs/9799919799/functions/write.html) defines short writes.
