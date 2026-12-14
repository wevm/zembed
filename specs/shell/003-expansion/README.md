# SH-003. Word expansion

**Expansion turns each selected argument word into one byte string in a fresh script scope.**

## Motivation

Inspection must not evaluate arguments. Execution needs the status and variables at the
point of use, not at parse time.

## Design

```text
word -> literal -> text after quote removal
     -> dynamic -> scan raw spelling with current variables and status
```

The variable map starts empty and status starts at zero. Standalone assignments update
the map from left to right. Names start with an ASCII letter or underscore and continue
with those characters or digits. Assignment prefixes on named commands lack support.

Single quotes preserve literal bytes. In assignments and double-quoted `printf` values,
`$name` and `${name}` insert the value or an empty string. `$?` inserts decimal status.

Unquoted argument expansion and unresolved utility options block admission.
A backslash quotes the next
character outside quotes. Inside double quotes it protects only backslash, double quote,
dollar, backtick and newline. An escaped newline disappears.

## Laws and invariants

- **Cardinality.** Spaces and empty values preserve one argument. No field splitting,
  pathname expansion or second parse applies to inserted bytes.
- **Placement.** Dynamic command names and redirect targets block admission. Command
  substitution and arithmetic expansion never execute.

## Alternatives

POSIX field splitting needs a second decision about argument boundaries after substitution.
Keeping one argument per word avoids that change in shape.

## Verification

The [SDK probe](../../../tools/shell_probe.zig) prints `[a b]1`. This checks quoted
substitution and status, not all escapes.

```sh
# Keep a space in one argument and read the preceding failure.
zig build shell-probe
./zig-out/bin/shell-probe -c 'x="a b"; false; printf "[%s]%s" "$x" "$?"'
```

## References

[Word scanner](../../../src/shell/parse.zig), [expander](../../../src/shell/execute.zig),
[grammar](../001-grammar/README.md).

### Prior art

[POSIX.1-2024 §2.6.2][p]
defines the braced name boundary that separates a parameter from adjacent text.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_06_02

[Specs](../../README.md)
