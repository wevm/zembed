# SH-016. Named snapshot views

**A view reads exact file names and bytes from the caller's snapshot without a host filesystem.**

## Motivation

A name and its bytes establish neither a directory listing nor ownership, permissions or dates.
The snapshot cannot support directory walks, `tree`, `fd`, allocated block counts or long listings.

## Design

The utility validates syntax, resolves every operand, then emits bytes to the caller's writers.
The first matching entry wins. A missing key returns `Denied` before output.
The utility never substitutes stdin, enumerates children or resolves aliases.

Paths must be relative or start with `/work/` or `/tmp/`. Reject leading `-`, NUL, empty components, `.` and `..`.
The grammar accepts at most 128 arguments of at most 4096 bytes each.
Other syntax returns `Unsupported`.

| Command | Output |
| --- | --- |
| `ls [-1 or -r] FILE...` | One name per line in byte order, reversed for `-r`. |
| `find FILE... [-print or -print0]` | Operand order with newline or NUL separators. |
| `stat -c FORMAT FILE...` | Literals, `%n` name, `%s` byte count, `%%` percent and newline. |
| `du -b FILE...` | Byte count, tab and name once per key. Also accepts `--bytes`. |
| `cmp [-s] A B` | First difference or EOF diagnostic. `-s` and `--silent` suppress both. |
| `diff -q A B` | Print both names if bytes differ. Also accepts `--brief`. |
| `comm [-123] A B` | Tab-separated columns. One cluster of up to three digits suppresses columns. |
| `join A B` | Match first fields, split on blanks and emit one space between fields. |

`cmp` and `diff` return status 1 for different bytes. Other successful runs return 0.
`comm` requires byte order on whole lines and `join` on first fields.
Both reject disorder with `Unsupported` and accept a final line without a newline.

The buffer host also accepts stdin as `-` for `cmp` and `diff`. One `cmp` operand implies stdin as the second.
Direct jobs require explicit files instead. They read each distinct key once in operand order.
A missing read returns status 1. A denied read stops the job without output.

Direct `ls [-1] [PATH]` requests names from the private volume. An omitted path or `.` selects the current directory.
The volume checks read access before lookup. It returns the literal operand for a regular file.

For a directory, list immediate children in byte order, including empty directories but excluding dot names.
Terminate each name with LF. Above 16 KiB, exit 125 without a partial listing.
Two operands or `-r` retain the exact file behavior.

## Laws and invariants

Lookup admits 4096 entries and charges at most 16 MiB of equal-length key comparisons.
Each two-file command admits 16 MiB per input. Exceeding either limit returns `Limit`.
The caller bounds both writers.

Each merge step advances at least one input. `join` replays equal right keys for each left match.
Its 64 MiB budget charges both line lengths plus one per pair and the next unmatched right line.
Exhaustion returns `Limit`.

## Alternatives

Inferring directories from shared prefixes would expose names without explicit operands.
Indexing all rows would require scratch proportional to the line count instead of two cursors.

## Verification

A scratch Zig host compared stdout, stderr and status against GNU tools with `LC_ALL=C`.
The 654 cases covered empty files, binary differences, repeated keys, final newlines and masks.
Separate checks covered absent keys, traversal, unsupported syntax, disorder and limits.

## References

[View](../../../src/utils/view.zig) and [utility context](../../../src/utils/context.zig).

### Prior art

GNU [coreutils](https://www.gnu.org/software/coreutils/manual/coreutils.html) defines byte counts
and merge formats. GNU [diffutils](https://www.gnu.org/software/diffutils/manual/diffutils.html)
defines comparison statuses. GNU [findutils](https://www.gnu.org/software/findutils/manual/)
defines print actions.
