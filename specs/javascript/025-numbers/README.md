# JS-025. Numbers

**The engine computes with binary floating-point Numbers and bounded exact BigInts, with separate rules for conversion, comparison and arithmetic.**

## Motivation

A Number must fit in a value slot, preserve negative zero and represent infinities.
Its shortest decimal spelling must read back to the same value, but a request for more
digits must expose the stored value, not pad that spelling.

A BigInt must retain every integer bit, even when a Number cannot distinguish adjacent
integers. Its cost can grow with both operands. The engine needs limits on intermediate
storage and work, not just on the result that reaches the stack.

## Design

### Two representations

Binary64 stores a sign, an exponent and a fraction in 64 bits. Some bit patterns denote
NaN (not a number). The engine reserves one group of those patterns for tagged values.
`Value.number` maps every NaN to `0x7FF8000000000000` before it enters a slot.

```text
value slot, high bits first
Number   | sign:1 | exponent:11 | fraction:52                 |
BigInt   | 0xFFF9:16 | bigint tag:16 | heap offset:32         |
                                            |
                                            v
bytes cell  | header:16 bytes | limb[0] | ... | limb[n-1] | spare room |
            | len = 4*n       | least significant first                |
            | pad = sign      |
```

A **limb** is an unsigned 32-bit digit in base $2^{32}$. A limb product fits a 64-bit word
on both native and WebAssembly targets.

For $n$ limbs, let $a_i$ denote `limb[i]`. The sign byte $s$ equals one for negative
values and zero otherwise.

$$
\mathrm{value}=(-1)^s\sum_{i=0}^{n-1}a_i\,2^{32i}.
$$

`seal` turns a work cell into a value. It removes high zero limbs from the logical length,
checks the bit length and clears the sign for zero. The limit is $2^{20} - 1$ magnitude bits,
or at most 32,768 limbs. The allocation can exceed the logical length.

### Operator selection

Addition first considers the primitive values of both operands. If either is a string,
addition concatenates their text. On the numeric path a BigInt requires another BigInt.
Mixed arithmetic raises `TypeError` rather than silently dropping precision.

```mermaid
flowchart TD
    A[Addition after conversion to primitives] --> S{Either a string?}
    S -->|Yes| T[Convert to text and concatenate]
    S -->|No| N[Convert to numeric values]
    N --> K{Numeric kinds}
    K -->|Two Numbers| F[Binary64 addition]
    K -->|Two BigInts| B[Add signed integers]
    K -->|Mixed| E[Throw TypeError]
```

Number arithmetic uses binary64. Remainder follows the dividend's sign, including at zero.
With suitable fused multiply-add support, `rem` tries a residual from a truncated
quotient. It accepts only a magnitude in $[0,\lvert\mathrm{divisor}\rvert)$, since division can round
across an integer. Other paths handle integer operands, special values and floating remainder.

Number bit operations truncate finite inputs toward zero and reduce modulo $2^{32}$.
Nonfinite inputs contribute zero. `ToInt32` reads those bits as a signed two's complement
word. Shifts use only the low five count bits. Unsigned right shift reads the left word
as unsigned and returns a Number.

| Boundary | Rule |
| --- | --- |
| `BigInt(number)` | Expand a finite integer into limbs, otherwise raise `RangeError`. The implicit `ToBigInt` operation rejects Numbers. |
| `Number(bigint)` | Keep 53 significant bits. Round to nearest, breaking ties toward an even low bit. Overflow yields signed infinity. Implicit `ToNumber` rejects BigInts. |
| Mixed relational comparison | Handle NaN as unordered and infinities separately. Compare signs, then compare the exact integer part of the Number with the magnitude. A fraction breaks a tie before sign reversal. |
| Strict equality | Different numeric types never compare equal. BigInts of the same sign and magnitude compare equal regardless of cell offset. |

For conversion to Number, `toF64` retains up to 64 leading bits and a **sticky bit**,
which records whether any lower bit was one. This distinguishes an exact halfway case
from a larger remainder without first rounding to an intermediate float.

### Reading text

The Number scanner reads either width of [string](../026-strings/README.md) directly.
The calling operation determines how much input must match after leading whitespace.

| Operation | Accepted input | Failure |
| --- | --- | --- |
| `Number` on text | Whole trimmed decimal or infinity with optional sign, or unsigned binary, octal or hexadecimal with prefix. Empty means zero. | NaN |
| `parseFloat` | Longest decimal or infinity prefix with optional sign. An incomplete exponent stays outside the prefix. | NaN without a prefix |
| `parseInt` | Optional sign then a digit run in base 2 through 36. Base zero selects decimal unless `0x` selects hexadecimal. Base 16 also permits that prefix. | NaN for invalid base or missing digits |
| `BigInt` on text | Whole trimmed signed or unsigned decimal integer, or unsigned prefixed integer. Empty means zero. | `SyntaxError` for invalid syntax |

Decimal scanning tracks the point separately from the first 780 significant digits.
A nonzero discarded tail adds a final `1` to the normalized input for `std.fmt.parseFloat`.
The point includes the explicit exponent and clamps to $[-100000, 100000]$ for conversion.
Long input increases scan time without enlarging this buffer.

Power-of-two integer bases accumulate into a fixed unsigned integer before conversion to
binary64. Other nondecimal bases in `parseInt` fold 32-bit chunks into a float and can
round more than once. BigInt parsing instead multiplies and adds into limbs without rounding.

For $d$ digits in base $b$, including leading zeros, the BigInt parser estimates a need for
$\lfloor d\lceil\log_2 b\rceil/32\rfloor+2$ limbs. If this estimate exceeds `max_limbs`
by more than two, the parser checks syntax and then reports
a size error for valid digits. A small mathematical value alone does not guarantee admission.

### Writing digits

Decimal `toString` prints either zero as `0` and handles NaN and infinities separately.
Integers below $2^{53}$ in magnitude take a direct path. Otherwise `binaryToDecimal` supplies
the shortest round-trip digits. For nonzero magnitudes below $10^{-6}$ or at least $10^{21}$,
the writer uses exponent notation.

Requested precision needs a different calculation. Write a positive finite magnitude as
$m\cdot 2^e$ with odd integer $m$. For nonnegative $e$, shift $m$ left. For negative $e$,
compute $m\cdot 5^{-e}$ and place the decimal point using the scale $10^{e}$.

This expansion uses a private 96-limb integer and 1,100 bytes for digits, not a heap BigInt.
`roundTo` rounds the magnitude up on a tie and carries through runs of nines. The sign
comes from the original input.

| Method | Precision and notation |
| --- | --- |
| `toFixed` | Keep 0 through 100 fractional digits. Use ordinary `toString` at magnitude $10^{21}$ or above. |
| `toExponential` | Keep 0 through 100 fractional digits after one leading digit. Omission selects shortest digits. |
| `toPrecision` | Keep 1 through 100 significant digits. Use exponent notation for a rounded exponent below -6 or at least the precision. Omission selects ordinary `toString`. |

The methods convert a supplied digit argument before formatting. `toFixed` checks its
range even for a nonfinite receiver. The other two return nonfinite text before the range
check. An out-of-range digit count or a radix outside 2 through 36 raises `RangeError`.

For nondecimal Number fractions, the writer scales the residue and a tolerance together
by the radix. The tolerance starts at half the upward spacing, at least the smallest
positive binary64 value. The writer stops within tolerance or propagates a carry upward.
This is not the decimal shortest-digit algorithm.

BigInt output extracts groups of bits for power-of-two bases. Other bases divide a copy by
a power of the radix that fits one limb, writing remainders from right to left. Decimal
uses $10^{9}$. Only the most significant chunk can omit leading zeros.

### Exact arithmetic and resource limits

For like signs, addition adds magnitudes. For unlike signs, it subtracts the smaller
magnitude from the larger and keeps the larger operand's sign.

Multiplication accumulates all limb products. Exponentiation scans exponent bits from
high to low. It squares the result at each bit and multiplies by the base for each set
bit. Two buffers alternate roles.

Division by one limb carries the remainder down the dividend. For a dividend of $m$ limbs
and a divisor of $n$ limbs with $m \ge n \ge 2$, Knuth's algorithm D uses these steps:

1. Shift both magnitudes until the divisor's top bit is one. Reserve an extra dividend limb.
2. Estimate each quotient digit from the leading dividend pair and the leading divisor limb.
3. Refine the estimate with the next divisor limb and subtract the estimated product.
4. On underflow, decrement the digit and add back the divisor. Continue toward lower limbs.
5. Undo the shift on the remaining dividend to recover the remainder.

Bitwise operations generate two's complement limbs with one extra sign limb, then restore
sign and magnitude. `asUintN` keeps the low $n$ bits. `asIntN` subtracts $2^{n}$ when the
top retained bit is set. Both return zero for width zero.

Negative shift counts reverse direction. Right shift of a negative value increments the
shifted magnitude if any discarded bit was set. BigInt unsigned right shift raises
`TypeError`. Division or remainder by zero, negative powers and excessive magnitudes raise
`RangeError`.

A request for collection triggers instruction retry. Multiplication
and division reserve result and work cells before charging for their loops. For nonzero
operands of $m$ and $n$ limbs, multiplication charges $\lfloor mn/256\rfloor+1$ fuel units.
Formatting charges after allocating the output string, so retry can repeat conversion work.

An operation cannot pause inside a limb loop. The charge draws first from slice fuel,
then from the overdraft, the extra allowance for indivisible work. Insufficient combined
fuel exhausts both and raises `RangeError`. Fuel estimates do not bound wall time.

## Laws and invariants

- **Disjoint slots.** No Number carries the reserved tag prefix. Distinct signed zeros survive storage even though ordinary decimal output merges them.
- **Canonical magnitude.** A nonzero BigInt ends in a nonzero limb. Zero has no live limbs and no sign.
- **Division.** For nonzero $b$, quotient $q$ truncates toward zero. Remainder $r$ satisfies $a=qb+r$ and $\lvert r\rvert < \lvert b\rvert$. Nonzero $r$ has the sign of $a$.
- **Rounding boundary.** Mixed comparison must not round the BigInt to Number. Precision formatting must not round a shortest spelling instead of the stored magnitude.
- **Progress.** Given finite input, successful allocations and sufficient fuel, scans advance through units and arithmetic traverses bounded limbs or exponent bits. No intermediate product becomes a visible partial result.

## Alternatives

| Choice | Benefit | Cost under the same constraints |
| --- | --- | --- |
| Inline small BigInts in a second tag | Avoid a heap allocation for small results | Operators, hashing and comparison need paths for both representations and promotion on overflow. |
| Use 64-bit limbs | Roughly halve the limb count for long magnitudes | Full products and quotient estimation need double-width arithmetic beyond native WebAssembly integer operations. |
| Split large products recursively | Karatsuba reduces equal-length multiplication from quadratic work to $O(n^{\log_2 3})$ | Partial sums, scratch scheduling and a crossover threshold complicate reservation and fuel accounting. |

The current product needs $m+n$ output limbs and $O(mn)$ limb operations. Multi-limb
division reserves $m-n+1$, $n$, $m+1$ and $n$ limbs for quotient, remainder and the two
shifted inputs. These are derived capacities before alignment, not timings.

## Verification

The [differential runner](../../../tools/jsdiff.zig) compares the following cells with recorded
replies. Its tolerance for selected `Math` functions does not apply to these conversions.

| Claim | Evidence | Scope |
| --- | --- | --- |
| Text and precision | [Built-ins](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `number-methods` covers negative zero, precision and trailing junk. `number-digits-convert` checks throwing conversions and nonfinite receivers. |
| Integer boundaries | [BigInt cases](../../../tests/js/bigint.js) and [replies](../../../tests/js/bigint.out) | `bigint-conversions` rounds $2^{53} + 1$ to $2^{53}$. `bigint-compare` compares fractions and infinities. `bigint-bitwise` covers negative shifts. |
| Quotient correction and size | [BigInt cases](../../../tests/js/bigint.js) | `bigint-division-addback` exercises three overestimates and reconstruction. `bigint-limits` and `bigint-pow-near-limit` distinguish rejected growth from a representable large power. |
| Retry and slicing | [Cell simulation](../../../tests/sim/zembed.zig) | Compares schedules against the same engine. Its pause check excludes indivisible BigInt work. Seeds do not guarantee every arithmetic path. |

The [Lean execution model](../018-cells/lean/Execution.lean) uses mathematical integers for
numeric operands. Its stack results do not prove binary64 rounding or limb arithmetic.
No bounded TLA+ check establishes these algorithms. The cases do not exhaust decimal
midpoints or nondecimal fractions.

```sh
# Compare recorded cells and vary execution schedules.
zig build jsdiff -Djscase=number-digits-convert
zig build jsdiff -Djscase=bigint-division-addback
zig build jsdiff
zig build sim
```

## References

- [Value representation](../../../src/heap.zig), [conversion](../../../src/vm.zig) and [operator selection](../../../src/ops.zig)
- [Number conversion](../../../src/number.zig) and [method argument checks](../../../src/natives.zig)
- [BigInt arithmetic, limits and charges](../../../src/bigint.zig) and [cell execution](../018-cells/README.md)

### Research

[One discarded bit can change a BigInt conversion](research/README.md)

[Specs](../../README.md)
