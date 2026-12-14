# SH-005. Redirection

**Redirections bind a command's streams in source order against the private volume.**

## Motivation

Changing one destination must not silently move a stream that already copied it.
Replacing a destination must also preserve the effects of earlier opens.

## Design

```text
default streams or pipe -> ordered opens and copies -> command -> output
```

| Operator | Effect |
| --- | --- |
| `<`, `0<` | Read the literal path as input. |
| `>`, `1>`, `2>` | Create or truncate the stdout or stderr target. |
| `>>`, `1>>`, `2>>` | Open the target for append without truncation. |
| `2>&1` | Copy the current stdout destination to stderr. |

The shell sends utility stdout before stderr. A file destination receives an append of
the new bytes. A file error stops the call, not just that command.

## Laws and invariants

- **Order.** A later redirect changes the selected stream but cannot undo a prior open.
- **Copy.** A subsequent stdout redirect leaves a previous `2>&1` binding intact.

## Alternatives

Keeping only the final path per stream skips earlier truncations and changes which
permission failures the caller observes.

## Verification

The [SDK probe](../../../tools/shell_probe.zig) prints `AB`. Reading both files checks
creation of the superseded target and append, not diagnostic order.

```sh
# Open both files but send output only to the second.
zig build shell-probe
./zig-out/bin/shell-probe -c 'printf A > old > log; printf B >> log; cat old log'
```

## References

[Single commands](../../../src/shell/execute.zig), [pipelines](../../../src/shell/pipeline.zig),
[isolation](../008-isolation/README.md).

### Prior art

[POSIX.1-2024 §2.7][p]
requires left-to-right evaluation because later redirects can depend on earlier ones.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_07

[Specs](../../README.md)
