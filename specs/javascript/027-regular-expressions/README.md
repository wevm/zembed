# JS-027. Regular expressions

**A regular expression pairs a relocatable search program with a JavaScript object that owns the search position and the public match protocol.**

## Motivation

A match must select a path, not just accept or reject the input. Alternatives
have an order. A **capture** records the part of the input a group matched. A later test can
refer to that text, so two paths at the same instruction and input position can still differ.

The engine must abandon one path without leaking its captures into another. It must also
bound the space and work of a search without suspending inside native code. Separating the
program, the state of one search and the public object gives each a different lifetime.

## Design

### Program and object

The compiler reads UTF-16 code units. It counts groups before emission so a
reference can precede its group. An explicit stack tracks open groups, their alternatives,
capture boundaries and local modes. Jump offsets count bytes from the end of the instruction.
Moving a whole alternative preserves its internal jumps.

```text
program bytes, little-endian, no alignment between fields
0       1       2       4          8          12          16       16+C       16+C+N
| flags | G     | R     | C        | N        | format    | code   | names    |
| u8    | u8    | u16   | u32      | u32      | 0x31657a72| C bytes| N bytes  |
```

$G$ includes group zero, the whole match. $R$ counts 32-bit loop registers, temporary slots
for counts and positions. If any group has a name, the names section stores a NUL-terminated
UTF-8 string per group from 1 onward. An empty entry denotes an unnamed group. Otherwise $N$ is zero.

A literal places the program, original source and flag text in three adjacent constants.
`make_regexp` creates the object, not another compilation. The dynamic constructor instead
compiles into temporary storage and copies the program into a heap cell. Neither program
contains machine pointers or the object's writable `lastIndex` property.

| Boundary | Failure or limit |
| --- | --- |
| Flags | Unknown or repeated flags and the pair `u`, `v` cause a syntax error. |
| Group stack and numbering | The outer frame leaves 255 nested groups. Group zero leaves 254 captures. Exceeding either limit causes a syntax error. |
| Class and name | At most 65,534 ranges per emitted class. The 128-byte name buffer requires five free bytes before each character. Overflow rejects the pattern. |
| Repetition | Decimal counts saturate at $2^{31} - 1$. The compiler rejects reversed bounds. |
| Dynamic compilation | More than 4,096 pattern units or exhausted compiler storage raises `SyntaxError`. Without a compiler allocator the arena uses 64 KiB. Literal compilation propagates allocation failure separately. |

### Character tests

The **subject** is the input string. A position counts UTF-16 units even when the heap stores
one Latin-1 byte per unit. In Unicode mode (`u` or `v`), a valid surrogate pair forms one
character. The matcher moves a start inside a pair back to its first unit.

Character classes compile to sorted, merged ranges. Case-insensitive comparison maps equivalent
characters to one representative. Legacy mode uses uppercase equivalence on units and Unicode
mode uses simple case folding on code points. Property escapes read Unicode 17.0.0 tables.

With `v`, a class can also contain strings. The compiler combines nested sets by union,
intersection or subtraction. With `iv` it folds operands before set operations. It rejects
negation where the operand may contain strings. It tries longer strings first, then single
characters, then the empty string if present.

### Search state

A **choice** saves a path to try if the current path fails. **Backtracking** means undoing
changes back to the newest choice and resuming there. The matcher keeps choices and records
of old values on one stack, the **trail**. It never copies all captures at a branch.

```text
one attempt: instruction offset, subject position, trail top, innermost assertion marker
captures:    [start0 end0] [start1 end1] ... [start(G-1) end(G-1)]   signed 32-bit units
scratch:     | R registers | record 0 | ... | record k-1 | unused |
             0             4R                            4R + 16k bytes
```

An attempt clears the capture slots to `-1`, writes the start of group zero and begins at
instruction zero with an empty trail. A completed pair denotes a half-open interval. A
backreference compares that interval with the next input in the current direction. An absent
or empty capture consumes nothing.

| Operation | Forward action | On failure of the chosen path |
| --- | --- | --- |
| Alternative | Save the other instruction offset and subject position. Enter the first branch. | Restore both positions. |
| Capture or loop write | Record the slot and old value before a change. | Restore the old value and keep popping. |
| General repetition | Require the minimum, then prefer another iteration for a greedy loop or exit for a lazy loop. Stop at the maximum. | Try the saved exit or body. |
| Single-character repetition | Scan to the preferred length. One record can describe all remaining lengths. | Return one character for a greedy run or take one more for a lazy run. |

Outside assertions, rollback stops at the most recent alternative. An exhausted trail
ends the attempt at this starting position, not necessarily the entire search.

```mermaid
flowchart TD
    A[Try current path] -->|Match| M[Return capture spans]
    A -->|Mismatch| B{Next trail record?}
    B -->|Saved write| C[Restore old slot]
    C --> B
    B -->|Choice| D[Try saved alternative]
    D --> A
    B -->|None| F[Fail this start]
```

The compiler resets the captures inside a general loop before each iteration. Once the
minimum holds, a variable loop rejects an iteration that consumes nothing. A greedy run needs
no shorter alternative if the match ends there or the next mandatory test accepts a disjoint
set of characters.

A **lookaround** tests a subpattern without advancing the outer position. A marker saves that
position, the continuation and the enclosing marker. Lookbehind tests terms backward.
A successful positive assertion discards internal choices but retains undo records, so an
outer failure can still undo its captures.

A negative assertion succeeds only when the body exhausts its choices. Reaching its marker
during backtracking restores the entry position and resumes after the assertion. A successful
body instead rolls back its writes and fails the negative assertion.

### Public results and progress

`execRaw` reads and converts `lastIndex` even for a search that starts at zero. The global
flag `g` selects the stored position. Sticky `y` also selects it but forbids scanning ahead.
Without `y`, failure at one start advances to the next character, including a possible attempt
at the end.

For `g` or `y`, success writes the exclusive end and ordinary failure writes zero, including
a start beyond the subject. Otherwise `execRaw` leaves the property alone. Failure returns
`null`. Success produces substrings, `index`, `input` and `groups`. Unmatched groups yield
`undefined`. Flag `d` adds index pairs and their named counterparts.

An empty match can leave `lastIndex` unchanged. Global match and replacement loops advance
explicitly after it. `matchAll` copies the initial position into a separate matcher.
String methods consult symbol methods, and the general protocol calls an overridden `exec`.
It rejects a result other than an object or `null`.

Native shortcuts rely on the original prototype and constructor guards and a sole writable
numeric `lastIndex` on the expected object. A changed method can therefore run JavaScript
outside the native matcher. Its progress need not follow the built-in search rules.

### Work and reuse

The matcher allocates nothing. Each ordinary instruction and each record popped by
`backtrack` costs one step. A scan can skip impossible starts with a first-byte set or
consume a run within one instruction. Steps therefore measure neither bytes nor elapsed time.

The host supplies fuel and an overdraft, a reserve beyond the slice.
A match spends fuel first. Exhausting steps clears both balances and raises `RangeError`.
Insufficient scratch also raises `RangeError`, not a miss. On allocation retry the interpreter
restores both balances and the cumulative charge before repeating the instruction.

Global replacement can save just the whole match and the requested captures as offset-length
pairs. Outside the size-optimized build, `replaceSpans` can reuse those spans for subjects
of at least 1,024 units and fewer than eight references. It excludes a saturated budget.

Reuse requires the same collection epoch, program cell, ordered group numbers, subject content
and storage width. The width matters because search shortcuts can change step counts. The
cached charge must fit the current budget. A hit debits it and copies the current replacement
text, not the previous result.

## Laws and invariants

- **Path isolation.** At a resumed choice, every capture and loop slot must have its value at the split.
- **Priority.** The first successful path at the first eligible start wins. Skipping a start requires a necessary test that fails there.
- **Position units.** Character width affects movement, never the units of returned offsets.
- **Charge conservation.** Reuse spends the successful search's charge once. A discarded allocation attempt must not add a second charge.
- **Bounded search.** For a valid program, finite subject, finite scratch and finite step allowance, native search returns a result or a resource failure. This does not ensure success or bound arbitrary callbacks.

## Alternatives

| Strategy | Time | Space and semantics |
| --- | --- | --- |
| Copy state at each choice | Saving costs work proportional to $G + R$. Restoring a saved copy avoids walking changes. | Every open choice retains a full copy, even with no writes. |
| Undo trail | Constant work per saved write, rollback proportional to records crossed. Ambiguous patterns can explore exponentially many paths. | $8G$ capture bytes plus $4R+16k$ scratch bytes for $k$ live records. Repeated writes can cost more than a copy. |
| Merge paths by instruction and position | For simple regular patterns a set of active instructions can bound work by program size times subject length. | Two frontiers need space proportional to program size. Backreferences invalidate this merge unless the state also distinguishes captures. |

These costs follow from the representations. They exclude program storage and JavaScript
results. The compact repetition record reduces trail pressure without changing the general
search bound.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Aggregate charge | [Lean `Match.replay`](../018-cells/lean/Execution.lean) | Proves equal final balances and saturated charge for a list of costs whose sum fits, with initial charge below $2^{64}$. It does not prove cache selection or matcher costs. |
| Retry | [Simulation `retryFuel`](../../../tests/sim/zembed.zig) and [overdraft mutation](../../../tests/sim/zembed_strings.mutations.json) | Compares remaining fuel for 40 global matches on the default heap and a 1 MiB heap that forces collection. The mutation removes access to the reserve. |
| Protocol and character boundaries | [Builtin cases](../../../tests/js/builtins.js) and [replies](../../../tests/js/builtins.out) | `regexp-indices`, `regexp-empty-unicode-advance`, `regexp-symbol-protocol` and `regexp-unicode-sets` cover absent captures, pairs, overrides and string sets. |
| Replacement | [Span cases](../../../tests/js/regexp.js) and [replies](../../../tests/js/regexp.out) through [jsdiff](../../../tools/jsdiff.zig) | `regexp-ordered-groups` changes reference order and subject text. `regexp-capture-spans` crosses the 32-reference plan limit. Output alone cannot establish a cache hit. |
| Language conformance | [test262 runner](../../../tools/test262.zig) | Compares active cases with the [failure list](../../../tests/test262/zembed-failures.txt). The built-in prefix excludes syntax tests and the runner skips legacy features. |
| Measurement | [`cpu-regexp`](../../../bench/cells.zig) | Measures global matching and replacement on 20,000 words, not adversarial backtracking or a separate cache speedup. |

No bounded TLA+ model checks the matcher trail. The differential cases compare cell output
with recorded replies, not all paths through the compiler or every resource boundary.

```sh
# Check charge arithmetic, run the retry schedule and compare selected searches.
zig build proofs -Dlean="$(command -v lean)"
zig build sim
zig build mutate -Dpackets=sim-zembed
zig build jsdiff -Djscase=regexp-ordered-groups
zig build jsdiff -Djscase=regexp-unicode-sets
zig build test262 -Dtest262=vendor/test262 -Dtest262-only=built-ins/RegExp/
zig build cell-metrics
```

## References

- [Literal compilation](../../../src/compiler.zig): `regexpLiteral`
- [Program and matcher](../../../src/regexp.zig): `Parser`, `Header`, `Subject`, `Vm`, `exec`
- [Unicode properties](../../../src/unicode.zig) and [table generator](../../../tools/unicode.zig)
- [Native methods](../../../src/strings.zig): `compileRegExp`, `execRaw`, `run`, `replaceSpans`
- [JavaScript protocol](../../../src/builtins.js): `regexpExec`, `pristine`, `regexpMethods`
- [Instruction retry](../../../src/run.zig) and [cell budgets](../018-cells/README.md)
- ECMA-262 §§22.1.3, 22.2 and Annex B. The test262 corpus revision is `7ab7fafa`.

### Research

[Reusing regular expression matches without changing captures or fuel](research/README.md)

[Specs](../../README.md)
