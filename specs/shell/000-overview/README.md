# SH-000. Shell and utilities

**Zembed's proposed shell will run its own parser, builtins and utilities in the caller's workspace.**

## Motivation

A harness needs to distinguish a literal argument from shell syntax. A pipeline must also
make progress when one stage fills a pipe while another waits for a file.

## Design

`sh()` registers the [shell](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/sh.html)
and its utilities. `os.sh.exec` accepts source. Implement the shell and utilities in Zig from
scratch. Use the same code on native and Wasm hosts.
Document the supported syntax and options separately from Bash and GNU utility compatibility.

```text
State at a pipeline boundary:
shell      parsed words and quoting | expansion cursor | variables | child IDs
utility    input cursor | work in progress | unacknowledged output
kernel     open files | bounded pipes | wait tickets | remaining budget
```

Parse the complete script before dispatch. Reject unsupported syntax before any stage starts.
Expand words only when execution reaches their command. Connect each pipeline first, then
apply that command's redirections in source order. An append sends only the suffix.

Use one utility implementation for direct and shell calls. `cat` retains a chunk and its
write offset across waits. `sort` must bound its input and yield during comparison and merge.
The [kernel](../../core/001-kernel/README.md#program-admission) schedules each runnable stage.

Check a utility at use, even when expansion supplies its name. A builtin must use the same
resource checks as an external command. A missing command or denial never selects a host shell.

## Laws and invariants

- **Scheduling.** Yield returns the stage to the ready queue. A blocked stage needs a matching wake. Neither grants more fuel.
- **Streams.** Advance a write by the acknowledged count. Report EOF only after the last writer closes and the buffer drains.
- **Recovery.** A durable pipeline needs portable state for every stage, including undelivered counts. A local wake cannot restore a lost driver.

## Alternatives

[Direct commands](../../core/001-kernel/README.md#direct-commands) accept literal arguments and need
no parser. Feeding source to a host shell instead would depend on the host's installed programs
and filesystem.

## Verification

The [kernel model](../../core/001-kernel/tla/Kernel.tla) covers a one-byte pipe, not a shell.
Compare supported syntax with a pinned reference shell on defined POSIX inputs. Check exit
status, both output streams and final files on native and Wasm hosts.

- **Descriptor order.** Redirect the producer's stdout to a file. The file receives the output and the pipe reader observes EOF.
- **Redirection.** Sort `Zoe\nAda\n` into a private file. After exit zero, `os.fs.readText` must return `Ada\nZoe\n` as text.
- **Partial write.** Drain `A` before the producer receives its count for `AB`. The next write must offer only `B`.
- **Denial.** Permit `sh` without `sort`. Neither a computed command name nor direct execution may run `sort`.

## References

[Pipes and output](../../core/001-kernel/README.md#pipes-and-output) and [volume commits](../../core/002-volume/README.md)

### Prior art

[POSIX shell commands](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html)
define expansion and redirection order. Section 2.9.2 assigns pipe endpoints before redirections.

[Nanocode's psh driver](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/shell/src/shell.rs#L406-L421)
requests another poll on yield and waits for a wake on block. This distinction prevents a full pipe from spinning.

[Specs](../../README.md)
