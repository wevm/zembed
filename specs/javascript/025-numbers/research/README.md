# One discarded bit can change a BigInt conversion

At 2⁵³, consecutive binary64 integers differ by two. The integer 2⁵³ + 1 falls exactly
halfway between them. Conversion rounds down to the even significand. A comparison with
2⁵³ must still report that the original integer is larger.

## Distinguish an exact tie from a truncated tail

Consider 2¹⁰⁰, where the spacing is 2⁴⁸. Adding 2⁴⁷ produces a tie. Adding one more unit
puts the value above halfway, even though both integers have the same leading 64 bits.
Rounding from those bits alone makes the two answers equal.

Conversion can summarize all the missing bits with one flag: did any discarded bit equal
one? At a tie in the retained prefix, that flag forces an upward step in magnitude.
Otherwise the low bit of the retained significand decides an exact tie.

Mixed comparison needs a different operation. Converting the integer first discards exactly
the distinction that comparison must preserve. Comparing magnitudes before rounding also
keeps an integer distinct from a fractional Number with the same integral part.

## Evidence

Inspect the [conversion loop](../../../../src/bigint.zig#L287-L314) and compare the
[recorded replies](../../../../tests/js/bigint.out) with `zig build jsdiff -Djscase=bigint-conversions`
and `zig build jsdiff -Djscase=bigint-compare`. The [first case](../../../../tests/js/bigint.js#L30-L34)
includes the tie at 2⁵³. The pair at 2¹⁰⁰ above follows from the 53-bit precision of binary64.
It illustrates the need for the flag rather than reporting another measured case.
