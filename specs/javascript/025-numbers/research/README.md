# One discarded bit can change a BigInt conversion

At 2⁵³, consecutive binary64 integers differ by two. The integer 2⁵³ + 1 falls exactly
halfway between them. Conversion rounds down to the even significand. A comparison with
2⁵³ must still report that the original integer is larger.

## Distinguish an exact tie from a truncated tail

Consider 2¹⁰⁰, where the spacing is 2⁴⁸. Adding 2⁴⁷ produces a tie. Adding one more unit
puts the value above halfway, even though both integers have the same leading 64 bits.
Rounding from those bits alone makes the two answers equal.

Only bit 0 differs, beyond the 64 bits that the conversion keeps.

```text
Lower Number L = 2^100             Upper Number U = L + 2^48

                  <--------- leading 64 bits --------->   discarded
Bit positions     100 through 48    47    46 through 37   36 through 0
                  53 bits to keep   half  next 10 bits    any 1 bits?
L + 2^47          1 then 52 zeros    1    all zero        no
L + 2^47 + 1      1 then 52 zeros    1    all zero        yes, bit 0

Half bit = 1  +-- no lower bits set --> exact tie --> even L wins
              +-- bit 0 set ----------> above half -> U wins
```

Conversion can summarize all the missing bits with one flag: did any discarded bit equal
one? At a tie in the retained prefix, that flag forces an upward step in magnitude.
Otherwise the low bit of the retained significand decides an exact tie.

Mixed comparison needs a different operation. Converting the integer first discards exactly
the distinction that comparison must preserve. Comparing magnitudes before rounding also
keeps an integer distinct from a fractional Number with the same integral part.

## Evidence

Inspect the [conversion loop](https://github.com/wevm/zembed/blob/v0.46.1/src/bigint.zig#L287-L314) and compare the
[recorded replies](../../../../tests/js/bigint.out) with `zig build jsdiff -Djscase=bigint-conversions`
and `zig build jsdiff -Djscase=bigint-compare`. The [first case](../../../../tests/js/bigint.js#L30-L34)
includes the tie at 2⁵³. A planted implementation that always rounded ties up failed it.

Node 26.13.1 and native Zembed `4bb5d02` both rounded 2¹⁰⁰ + 2⁴⁷ down to 2¹⁰⁰ and
2¹⁰⁰ + 2⁴⁷ + 1 up to 2¹⁰⁰ + 2⁴⁸. The first input rejects unconditional rounding up.
The second rejects truncation before the tie test.

Both hosts also reported `true` for `-(2n ** 70n) < -1e19`. The predecessor study found
that QuickJS-NG 0.18 returned `false` and excluded the input from that differential corpus
(`c4c08d96`, `DECISIONS.md`, lines 943–951). A second engine agreeing on common small inputs
would not settle this disagreement. The integer magnitude exceeds 10¹⁹ by over two orders of magnitude.
