# SH-017. File changes

**A utility changes only exact target buffers and checks all limits before it writes.**

## Motivation

Read access must not imply permission to replace or delete a file. A missing grant or short
buffer must not leave a partial copy, remove a source or emit a partial stream.

## Design

```text
literal arguments -> validate syntax -> check grants and sizes -> commit
snapshot or stdin ----------------------------^                  |
                                               stdout and targets v
```

The host supplies immutable `files` for reads and separate `targets` for edits. Each table
uses unique byte names. A target holds a buffer and a length. Null means absent. Zero means
present and empty. The host keeps all writable regions disjoint from each other and all inputs.

| Syntax | Effect |
| --- | --- |
| `cp SRC DEST` | Replace DEST with the SRC snapshot. |
| `mv SRC DEST` | Copy the snapshot, then remove SRC. Both names need targets. |
| `rm [-f] FILE...` | Remove each file. Only `-f` permits absent files or no operands. |
| `split [-b N or -l N] [INPUT [PREFIX]]` | Write chunks of N bytes or lines. |
| `sponge [-a] [FILE]` | Replace FILE with stdin or append with `-a`. Without FILE, emit stdin. |
| `tee [-a] [FILE...]` | Emit stdin and replace each file or append with `-a`. |
| `touch FILE...` | Create absent files without a clock. Preserve existing bytes. |
| `truncate -s N FILE...` | Set each length to N bytes. Fill extensions with zeros. |

`split` defaults to 1000 lines, stdin and prefix `x`. Input `-` selects stdin. Each LF ends a
line. Keep a final fragment, but create no empty chunk. Require an exact grant for each output
name from `PREFIXaa` through `PREFIXzz`. The prefix alone grants nothing.

Counts take separate decimal `u32` arguments. Only `truncate` accepts zero. Reject other
options, empty names, NUL, leading hyphens except stdin, and duplicate operands except a
`split` prefix equal to its input. Names undergo no path resolution.

### Private jobs and shell commands

The [direct jobs](../../../tests/sdk/examples/jobs.zig) use the same private volume operations as the shell.
The driver checks grants at each request. A rename checks both paths under one volume lock.
Neither `mv` nor `rm -f` applies to `/tmp` or a mount.

If cancellation interrupts a pending rename or removal, the job reports `uncertain`.
A pending directory listing has no effect, so cancellation reports `cancelled`.

The [shell](../../../tests/sdk/examples/shell.zig) uses the private volume instead of target buffers.
It requires `fs` and literal paths. Admission checks both endpoints before any command runs.
Workspace commands cannot use pipelines or mounted files, including through redirects.

| Syntax | Volume operation |
| --- | --- |
| `cp SRC DEST` | Read at most 65,536 bytes, then create or overwrite DEST. |
| `mv SRC DEST` | Rename SRC over DEST without a copy. Require both read and write access to SRC. |
| `rm -f FILE` | Remove one file. Ignore a missing file. |
| `touch FILE` | Append zero bytes. Create the file if absent. |
| `truncate -s 0 FILE` | Create or overwrite with zero bytes. |

Each change requires write access to its destination. A copy also requires read access to
its source. It rejects larger sources before the copy writes. Admission checks grants,
not existence. A missing source fails at execution and does not roll back earlier commands.

## Laws and invariants

- **Authority.** Missing grants return `Denied`, even with `rm -f`. No target supplies input bytes.
- **Limits.** Invalid target lengths, capacity overflow or more than 676 chunks return `Limit`.
- **Atomicity.** Failure preserves targets and stdout. The call requires exclusive access.
- **Status.** Success returns zero. An absent source target for `mv` or absent file for plain
  `rm` returns one. No command writes stderr.

## Alternatives

Staging copies costs space proportional to output. Two passes over stable input check each
target before mutation without scratch. This contract excludes concurrent edits and recovery
after a crash.

## Verification

Check `tee` with stdout one byte short and with a short second append target. Check `split`
with a missing final grant. Both cases must leave earlier targets intact. Copy a binary
snapshot that differs from its target to distinguish read access from edit access.

## References

[Native implementation](../../../src/utils/change.zig) and
[utility coverage](../000-overview/README.md#utility-coverage).

### Prior art

Nano `3bd6e6f9`, `crates/patches/psh/crates/psh-utils/src`, supplies the comparison for
`cp.rs`, `mv.rs`, `rm.rs`, `tee.rs`, `touch.rs`, `small.rs` and `lines.rs`. Unlike those
filesystem commands, these operations access no directories, metadata or host streams.
