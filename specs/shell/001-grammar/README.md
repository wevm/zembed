# SH-001. Script grammar

**Inspection and execution parse the same complete UTF-8 script before any command runs.**

## Motivation

A malformed suffix must not leave effects from a valid prefix. Command discovery also
needs to distinguish quoted operators from control flow.

## Design

The executable subset groups simple commands into pipelines, then lists.

```text
list      = pipeline (separator pipeline)* [terminator]
pipeline  = command ('|' command)*
command   = (word | redirect)+
separator = terminator | '&&' | '||'
terminator = ';' | newline
```

Each stage of a multi-command pipeline requires a command name. Only a standalone
command can consist of assignments or redirects alone.

The scanner skips blank lines, spaces, tabs and comments that start at a token boundary.
Empty input succeeds. Each command retains its words, ordered redirects and next operator.
Each word retains its raw spelling, text after quote removal and starting byte offset.

The parser also records nested commands in substitutions, groups and function bodies for
inspection. These forms and background lists cannot dispatch. Invalid UTF-8 or NUL raises
`InvalidText`. An open quote, missing redirect target or trailing pipe raises `Syntax`.

## Laws and invariants

- **Structure.** Quoted operators contribute text, not links between commands.
- **Selection.** Lists advance left to right. `&&` selects on zero and `||` on nonzero.
  A skipped pipeline preserves the previous status. A terminator selects unconditionally.

## Alternatives

Parsing one command at a time needs less retained syntax but cannot reject a malformed
suffix before dispatch without a separate pass.

## Verification

The [SDK probe](../../../tools/shell_probe.zig) prints only `yes` here. This checks list
selection, not the full POSIX grammar.

```sh
# Check that a skipped command preserves failure.
zig build shell-probe
./zig-out/bin/shell-probe -c 'false && echo no || echo yes'
```

## References

[Parser](../../../src/shell/parse.zig), [admission](../002-admission/README.md),
[list execution](../../../src/shell/execute.zig).

### Prior art

[POSIX.1-2024 §2.3][p]
defines how quotes protect token boundaries during recognition.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_03

[Specs](../../README.md)
