# SH-004. Command registry

**The shell resolves literal names against embedded code and checks the view's program grants.**

## Motivation

A caller must distinguish absent code from a scoped denial without consulting the host's
search path.

## Design

```text
literal name -> registry -> program grant -> option check -> admission
                missing     denied           unsupported-option
```

The registry combines `:` and `exit` with the [utility table](../../../src/utils/root.zig).
The [basic group](../../../src/utils/basic.zig) supplies `cat`, `echo`, `env`, `false`,
`printenv`, `printf` and `true`.

With `sh()` and `python()`, the literal names `python` and `python3` both select
the embedded interpreter. Each must stand alone in its group. A list can sequence these commands
or branch on their exit status. Reject a pipeline stage or redirection on either name.

Without `python()`, both names lack support. With registration, a view that retains
`sh` but omits `py` denies both names. [Admission](../002-admission/README.md) rejects
either case before any prefix runs, even if a branch would skip the command.

Pass the argument vector to the embedded interpreter, never a host executable.
Each invocation starts with fresh globals and has no recovery path.

`:` succeeds. Standalone `exit` stops the script with the current status or one explicit
decimal byte. An invalid status yields 2.

Inspection records literal names in walk order, including repeats. A computed name yields
`dynamic` and a path yields `by-path`. The walk recognizes local function names and looks
inside wrappers and literal `sh -c` or `bash -c` scripts without enabling those forms.

The walk follows combined flags such as `-lc`, option arguments and literal operands of
`command`, `env`, `timeout` and `gtimeout`. It maps reasons back through quote removal.
Dynamic scripts and `env -S` remain unresolved.

Synchronous `ls` accepts no argument, `.` or one absolute directory. It sorts immediate
nonhidden names by byte. Like the
[private file changes](../017-change/README.md#private-shell-commands), it runs outside
pipelines and the delayed file protocol. `sleep 0` consumes no clock time.

The shell opens a filter's single [file operand](../../../src/utils/root.zig) after its
explicit redirects. A view without `fs` cannot use a file operand or a file redirect.
Only an operand supplies a display name. In a pipeline or a standalone command,
`wc -c data` prints the count and `data`, while `wc -c < data` prints only the count.

## Laws and invariants

- **Discovery.** `missing` lists distinct absent names in first-use order, not denials.
  An unresolved wrapper can add `unknown`. Reasons carry byte offsets.
- **Dispatch.** The executor checks the name grant again and validates utility options
  after expansion. A positive inspection cannot authorize a different argument list.

## Alternatives

Resolving a path by its basename could substitute an embedded command for a different
program. Exact names keep that distinction visible.

## Verification

The [SDK cases](../../../bindings/ts/src/Shell.test.ts) distinguish missing `cargo` from
denied `printf` and reject `/bin/echo`. They do not cover every option combination.

The [workspace simulation](../../../tests/sim/shell.zig) enumerates 120 private lists
and repeats each with a late `cargo build`. It maps Nanocode's `/w` to `/work` and
excludes Python. It does not exercise live mounts or hand transport.

```sh
# Run the registry cases against the filesystem Wasm build.
pnpm --dir bindings/ts build:wasm
pnpm --dir bindings/ts test --run src/Shell.test.ts
```

## References

[Registry and walk](../../../src/shell/root.zig), [admission](../002-admission/README.md).

### Prior art

[POSIX.1-2024 §2.9.1.4][p]
distinguishes names with slashes from ordinary command search. Neither case invokes host
search here.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_09_01_04

[Specs](../../README.md)
