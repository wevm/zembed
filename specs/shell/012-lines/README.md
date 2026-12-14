# SH-012. Line filters

**A filter reads finite stdin and writes to a caller buffer without opening a file.**

## Motivation

The [shell](../000-overview/README.md) needs the same option check before and during dispatch.
Numeric order must distinguish values beyond the precision of a floating point number.

## Design

`accepts` and `run` share one parser. It accepts short option clusters, attached or separate
values, `--` and one explicit stdin operand `-`. Only `paste` accepts repeated stdin operands.
`tr` takes set operands instead. The parser rejects paths, long options and repeated value flags.

The dispatcher can supply one file instead of stdin for every filter except `tr`.
`wc` prints the literal operand and pads multiple counts to the digit width of the file size.
Unlike GNU, it preserves newlines in names and counts valid UTF-8 independently of locale.

| Name | Options and scope |
| --- | --- |
| `sort` | `-bfnrsuzC`, one `-k START[,END]` with optional `n` and `r` suffixes, one byte for `-t` |
| `uniq` | `-cdiuz`, `-f` fields, `-s` bytes, `-w` bytes |
| `wc` | `-clmwL`, ASCII whitespace and widths, `-m` counts UTF-8 code points or bytes on error |
| `head`, `tail` | `-qz`, `-n` lines or `-c` bytes with optional sign, initial `-N` |
| `cut` | `-b` or `-c` bytes, `-f` fields, `-d` byte, `-s` for fields, `-z`, up to 64 ranges |
| `tr` | `-cCdst`, byte ranges, ASCII classes, octal and common backslash escapes |
| `rev`, `tac` | No flags. Reverse UTF-8 code points per line or records with terminators. |
| `nl` | `-b a,t,n` (one style), `-i`, `-n ln,rn,rz` (one format), `-s`, `-v`, `-w` |
| `paste` | `-sz`, `-d` delimiter cycle with escapes, `\0` skips a delimiter |
| `expand`, `unexpand` | Uniform `-t` tab stops, `-i` for expand and `-a` for unexpand |
| `fold` | `-bs`, `-w` or initial `-N`, byte columns with tab and cursor controls |
| `column` | Table mode `-t` only, optional `-s` separator bytes, at most 128 columns |
| `fmt` | `-su`, `-w` or initial `-N`, paragraphs with equal indentation |

Unsigned decimal arguments fit `u32`. Layout widths range from 1 through 4096.
Each expanded set or delimiter list holds at most 512 bytes. Only opposite case classes
can pair as translation classes. No set repetition or equivalence syntax applies.

All targets use byte collation and ASCII case. Layout counts bytes rather than terminal
cells. `fmt` minimizes line shortfall and uneven widths but omits GNU punctuation costs.
`column` does not escape controls. Neither command consults terminal settings.

## Laws and invariants

- **Numeric order.** `sort -n` skips blanks and reads an optional minus and decimal prefix
  without an exponent. Empty prefixes count as zero. Integer digit counts precede digit
  comparison. Fraction comparison ignores trailing zeros.
- **Ties.** The whole record breaks ties unless `-s` or `-u` applies. Unique output retains
  the first record. `sort -C` returns 1 for disorder without output.
- **Records.** Newline ends a record. `-z` selects NUL. A final delimiter adds no extra record.
  `sort` and `uniq` terminate the final record even if stdin did not.
- **Bounds.** Input above 16 MiB or excess table columns return `Limit`. Sort borrows one
  slice per record. Paragraph layout stores one entry per word. Caller scratch bounds both.
  Exhaustion returns `OutOfMemory`. A full writer returns `WriteFailed`.

## Alternatives

A host command would depend on installed programs and locale. A floating point key would
merge distinct decimals. The current synchronous interface cannot yield inside sort or
checkpoint an interrupted write. It does not implement the shell scheduler.

## Verification

A scratch Zig 0.17.1 host compared status and both streams against GNU coreutils 9.7
and util-linux 2.41.5 on Linux under `C.UTF-8`. All 460 comparisons matched.
The host rejected 16 unsupported invocations. The checks did not cover Wasm or cancellation.

The cases include empty input, missing final newlines, NUL records, UTF-8, and 20 seeded
100-record inputs. For `sort -nu`, `9007199254740993` and `9007199254740992` must survive
in ascending order. `-2.20` and `-2.2` must retain only the first spelling.

## References

[Filters](../../../src/utils/lines.zig) and [caller context](../../../src/utils/context.zig).

### Prior art

[GNU sort](https://www.gnu.org/software/coreutils/manual/html_node/sort-invocation.html)
defines the exact decimal comparison and the fallback to whole records.
[util-linux column](https://man7.org/linux/man-pages/man1/column.1.html) defines table mode.
