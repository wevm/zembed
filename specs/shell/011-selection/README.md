# SH-011. Selection on standard input

**A selector reads one byte slice and writes to the caller's buffers without host access.**

## Motivation

Inspection must distinguish a supported expression from an arbitrary program before dispatch.
A selector needs no filesystem, process, or network authority.

## Design

Inspection and execution parse the same literal arguments. Each command accepts at most 32
arguments of 4096 bytes each. The [dispatcher](../010-utilities/README.md) resolves a single
granted input for search, editing and field selection before the selector runs.
`sed` and `jq` also accept a trailing `-` for stdin. A `jq` file requires an explicit
filter without null input. Never treat an unsupported filter as a file.
The direct utility API returns `Limit` for input over 16 MiB or exhausted scratch or output.

```text
name + arguments -> selector plan
stdin + plan     -> records -> stdout, stderr, status
```

### JSON

`jq` accepts UTF-8 JSON values, one filter and the short flags `-r` (raw strings), `-c`
(compact JSON) and `-e` (status from the last result). The default filter is `.`.
`-j` joins raw results, `-n` supplies null, `-M` selects plain output and `-s` collects inputs.

Combine up to 16 ASCII identifier fields, unsigned decimal array indices and at most one
`[]` iterator. Pipes can join paths, `length`, `type`, `values`, `keys` and `keys_unsorted`.
`select(.field == literal)` compares one field with a JSON scalar. Numbers compare as binary64.
Iteration visits array elements
or object values in input order. A missing field or index emits `null`.

The parser keeps one document in scratch, or all documents with `-s`. Output permits 64 nested containers. The writer
preserves number spellings and uses Zig's string escapes. These can differ from jq.
Invalid JSON or incompatible types produce a short diagnostic and status 5.

### Lines

LF separates records. `sed` preserves a missing final LF. Search and field output append LF.
Search requires `-a` for input with NUL. Patterns match bytes and fold ASCII case only.

The [matcher](../../../src/utils/pattern.zig) fits atoms and branch ends in 64 bits.
It accepts `^`, `$`, `.`, bracket ranges, negation and `*`. Named ASCII classes include
`alpha`, `alnum`, `digit`, `xdigit`, `lower`, `upper`, `space` and `print`.
Extended patterns add `+`, `?` and top-level alternatives. Basic patterns use `\+` and `\?`.

Line selection tracks all active positions in one pass. Extraction chooses the leftmost longest
match, even for `rg`, which can prefer the first alternative upstream.
Extraction permits 67,108,864 position visits per call. Exhaustion returns `Limit`.
Groups, counted repeats and backreferences fall outside this grammar.

- **Search.** `grep`, `egrep`, `fgrep` and `rg` take one pattern of up to 256 bytes.
  Short flags include `-a`, `-c`, `-i` (ASCII), `-n`, `-o`, `-q`, `-v` and `-x`.
  `-w` checks word boundaries and `-m N` caps selected lines.
  `-o` requires a nonempty pattern and excludes `-c` and `-v`.
- **Patterns.** `--` or `-e` can precede the pattern. `-F` or `fgrep` admits metacharacters.
  `-E` and `egrep` select extended patterns and exclude fixed mode. `rg` defaults to extended patterns.
  No match returns 1. Only `rg -c` suppresses a zero count.
- **Editing.** `sed` accepts `-n`, `-E` or `-r`, optional `-e` and one command.
  `p` and `d` accept a line number, `$`, a numeric range or `/pattern/`.
  `s/old/new/` accepts `g`, `p`, `i`, `I`, delimiters from `/#|:@,` and `&` for the match.
- **Fields.** `awk`, `gawk`, `mawk` and `nawk` split on runs of spaces and tabs by default.
  `-F` takes one ASCII separator. `-v` sets `FS`, `OFS` or `ORS`.
  An extended `/pattern/`, `NF`, `!NF` or one comparison can guard a print block.
  Compare a field, `NF` or `NR` with a decimal or quoted string. A bare condition prints matching records.
  Print the record or up to 16 comma-separated fields, `NR`, `NF` or `$NF`.
  `END {print NR}` counts records.

## Laws and invariants

Inspection reads no input. Each successful line step consumes at least one byte.
After an empty match the next search advances one byte. JSON traversal uses an explicit output stack.
Execution stops on a failed write. The direct call has no deferred I/O or cancellation point.

## Alternatives

A full expression interpreter needs separate work and memory limits. A fixed plan rejects
unsupported forms instead of passing them to a host program.

## Verification

Compare stdout, stderr and status on Linux against jq 1.7, GNU sed 4.9, GNU grep 3.11,
ripgrep 14.1.0, GNU Awk 5.2.1 and mawk 1.3.4 (20250131). Native probes also compare
with forced psh utilities at nano 3bd6e6f9. Five jq errors differ in diagnostic text.

`zig build test-utils` exercises selection on native and Wasm. Stream admission checks the
same registry as execution. The shell resolves a trailing input operand through its file grants.

```sh
# Compare the reference outputs with the same arguments and input on the direct utility API.
printf '%s\n' '[{"name":"Ada"},{}]' | jq -r '.[].name'
printf 'aa\nb\nc' | sed -n '2,3p'
printf 'a,b\n' | awk -F, '{print NR,$2}'
printf 'aa\nAb\n' | grep -ni a
printf 'b\n' | rg -c a
```

## References

[Selectors](../../../src/utils/select.zig) and [shell overview](../000-overview/README.md).

### Prior art

The [jq 1.7 manual](https://jqlang.org/manual/v1.7/) defines the value stream and raw output.
The [GNU grep manual](https://www.gnu.org/software/grep/manual/grep.html) defines match status.
