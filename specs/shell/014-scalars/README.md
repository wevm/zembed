# SH-014. Scalar utilities

**Six utilities transform argument bytes or standard input without access to a host filesystem.**

## Motivation

Inspection needs the same grammar as dispatch. Large integers must not force a search or an
output stream of arbitrary length.

## Design

```text
Argument words, without the command name:
    parse -> reject unsupported forms
          -> lexical paths | bounded expression | sequence | factors | units
          -> fixed output and diagnostic buffers
```

Options precede operands. `--` ends options. Unknown forms return `Unsupported` rather than
GNU usage diagnostics. Inspection checks only arguments. Dispatch also checks input records.
The caller discards output on an error. A nonzero utility status still carries output.

| Command | Supported forms |
| --- | --- |
| `basename` | `NAME [SUFFIX]`, `-a` or `--multiple`, `-s` or `--suffix`, `-z` or `--zero` |
| `dirname` | One or more paths, `-z` or `--zero` |
| `expr` | ASCII, parentheses, `+ WORD`, `length`, `index` and `substr` on literal operands |
| `factor` | Unsigned decimal `u64` words, optional leading `+`, `-h` or `--exponents` |
| `numfmt` | `--from`, `--to`, `--suffix`, `--padding` with a nonzero width of at most 4096 bytes |
| `seq` | One to three decimals, `-w` or `--equal-width`, `-s` or `--separator` |

Path operations trim trailing slashes and preserve a root slash. A suffix must leave a nonempty
basename. Neither operation resolves dot components. Zero mode replaces each newline with NUL.

`expr` accepts up to 128 words. Precedence rises from `|` to `&`, comparisons, addition and
subtraction, then multiplication, division and remainder. Comparisons use signed integers when
both operands qualify and byte order otherwise. Arithmetic uses checked `i64` operations.

The result has status 1 for zero or empty text and 0 otherwise. Noninteger arithmetic and
division by zero produce diagnostics and status 2 unless a logical operator skips the result.
Overflow, regular expressions and nested string functions fall outside the grammar.

Without operands, `factor` reads whitespace-separated words and `numfmt` converts the first
field of each line. This field starts at byte zero and ends before a space, tab or newline.
The rest of the line retains its bytes, including any final newline.

`numfmt` supports `none`, `si`, `iec` and `iec-i`, plus `auto` on input. Unit letters span K
through E. Plain inputs use signed integers. Fractional units round away from zero for plain
output. Scaled output requires an integral base quantity. Field selection and custom formats
fall outside the grammar.

`seq` defaults the first value and step to one. The first value and step determine precision.
The last value determines an inclusive bound. Separators go between terms. Only nonempty output
ends in a newline. Zero steps, exponents and custom formats fall outside the grammar.

## Laws and invariants

- **Decimals.** At most 32 bytes encode a magnitude through `2^63 - 1` with up to nine decimal
  places. Scaling uses integer arithmetic. Exact zero has no minus sign.
- **Progress.** `seq` checks the count before output and returns `Limit` above one million terms.
  `factor` shares one million trial divisors across the invocation. Each successful division
  reduces the remainder by at least half. Exhaustion returns `Limit`, never an unverified prime.
- **Storage.** Each expression stack holds at most one entry per word. Fixed writers bound
  repeated separators and suffixes. No command allocates memory from the host.

## Alternatives

Floating point supports a wider exponent range but can introduce negative zero. Unbounded
factor searches can handle larger primes but cannot guarantee a fixed work budget.

## Verification

A scratch Zig 0.17.1 host compared stdout, stderr and status with GNU coreutils 9.7 in the C
locale. All 221 calls matched. The sample included 100 integer sequences, 100 expressions,
three batches of unit conversions and 18 cases across all six commands.

The host also rejected 13 unsupported forms. `seq 1000001` and `factor 18446744073709551557`
reached `Limit`. A separate sweep of 100 decimal sequences found one difference:
`seq -w 1.8 -0.1 -0.3` prints `00.0` at zero where GNU prints `-0.0`.

## References

The [implementation](../../../src/utils/scalars.zig) uses the
[utility context](../../../src/utils/context.zig) from the [shell](../000-overview/README.md).

### Prior art

The [GNU coreutils manual](https://www.gnu.org/software/coreutils/manual/coreutils.html)
defines path handling, expression precedence, sequence formatting and scale names.
