# JS-021. Loop specialization

**Loop specialization replaces a prefix of complete iterations with a bounded register program or a loop over a known data layout.**

## Motivation

The compiler must support arbitrary JavaScript values at a loop head. During execution,
the same loop may use only numbers and stable data fields. A batch can check that narrower
contract once where possible and dispense with repeated stack operations.

The batch must preserve more than the final sum. Floating-point addition rounds after each
operation. A property read can invoke code. The next [fuel](../013-fuel/README.md) stop can
fall between the loop test and the jump back to it.

## Design

### Candidate and representation

[Transient tiering](../014-transient-tiering/README.md) supplies the bytes from the loop
head up to, but not including, the backward jump. That jump already spent its unit. The
[decoder](../../../src/js/loop/loop.blood) considers at most 96 bytes and emits at most 96 operations.

A register here holds a raw double, not a tagged JavaScript value. The decoder simulates
the expression stack with register numbers. A load can supply a register number directly.
A store can redirect the preceding operation's destination instead of adding a copy.

```text
Operation                    Numeric register file (256 doubles)
+------+------+------+-----+  0 .. 127   frame locals by slot
| op   | a    | b    | dst | 128 .. 223   temporary at 128 + byte offset
+------+------+------+-----+ 224 .. 231   field registers when in use
        byte indices         225 .. 254   extra scratch for selected forms
                             255          caller accumulator in iterator exchange
```

The upper ranges serve different forms, not independent allocations. The decoder rejects
combinations that would need conflicting interpretations. A literal field can also use 255
as a marker for metadata that the consumer must not read as a number.

An ordinary block starts with `<`, `<=`, `>` or `>=` followed by `jump_false`. Operation
zero records the test. Each arithmetic operation reads its inputs before writing its
destination. The store requires a sole pending result, so no older expression needs that slot.

Unsupported control flow, a missing numeric input or an unfinished expression rejects the
block. A zero-displacement jump needs no control transfer in the block but still costs fuel.
The separate iterator form does not require the leading comparison.

### Whole iterations

Let $F$ denote the slice fuel at entry, $c$ the cost of a successful iteration and $n$ the
remaining successful trips. A fixed-cost block can execute at most the following prefix.
The test that eventually fails belongs to ordinary dispatch.

For a comparison loop, $c$ counts the test, the back edge and any other polls on the
accepted path. After $k$ trips the program counter points at the loop head again.

$$
k=\min\left(n,\left\lfloor\frac{F}{c}\right\rfloor\right),
\qquad F_{\text{left}}=F-kc.
$$

The general interpreter need not predict $n$. It checks the balance and comparison before
each trip, executes the body in order, then subtracts $c$. On return it writes the final
numeric destinations to locals, selected fields or an accumulator in the caller.

The comparison and fuel checks protect the same boundary. Neither a failed test nor a
partly funded trip can publish a partial set of updates.

```mermaid
flowchart TD
    A[Load numeric registers] --> B{Full trip funded?}
    B -->|Yes| C{Loop test passes?}
    C -->|Yes| D[Update registers and debit trip]
    D --> B
    B -->|No| W[Write back completed trips]
    C -->|No| W
    W --> R[Dispatch at loop head]
```

A **counter fold** adds the current index to a running total, then changes the index by one.
`foldCounter` requires distinct index, bound and total registers. The index and bound must
be integers of magnitude at most 2,147,483,647.

The increasing form uses `<` or `<=`, the decreasing form `>` or `>=`. With nonnegative
distance in that direction, the trip count is the distance plus one for an inclusive test.
The fold computes the count once but still performs each addition in order.

### Exact series

Before `foldCounter`, `foldSeries` can replace repeated additions with one integer
calculation. It accepts a positive increasing index, a nonnegative integer accumulator
and a restricted term: the index, a positive integral multiple or its square.

Let $l$ and $h=l+k-1$ be the first and last indices of the funded prefix, with $k>0$.
For a fixed factor $a$, the linear and squared terms have closed forms:

$$
\begin{aligned}
\sum_{j=l}^{h}aj &= \frac{ak(l+h)}{2}, \\
\sum_{j=l}^{h}j^2 &= Q(h)-Q(l-1), \qquad Q(t)=\frac{t(t+1)(2t+1)}{6}.
\end{aligned}
$$

The engine uses 128-bit integers for these intermediates. Without a remainder, the
initial accumulator plus the sum must not exceed $2^{53}$. Nonnegative terms then keep
every partial sum exact in binary64.

With a positive integer modulus $m$ and initial accumulator $s$, the largest term plus
$\max(s,m-1)$ must fit that same bound. Only then can the engine move the remainder
outside the sum without losing a rounding step. Both paths still debit $kc$ fuel.

### Data access

A **projection** extracts selected data fields from a row into registers. It can represent
up to eight keys. A property cache suggests an index, not permission to use it. A miss can
still find the key elsewhere on the same object.

| Input | Guard | Work inside the batch |
| --- | --- | --- |
| Plain row | Own, nonprivate data fields on a plain object other than an arguments object | Check each key and load numbers or string lengths before updating the total. |
| Repeated rows | Integral period from 1 to 32, within the source, independent of index and total | Evaluate one period into a table, then add its entries in order from the current phase. |
| Numeric array | Nonempty array and in-range stop | Add elements in order. Return to dispatch before the first hole or nonnumber. |
| Unsigned byte view | `Uint8Array` or `Uint8ClampedArray`, valid span and in-range stop | Borrow the byte span. A length lookup requires the intrinsic getter. |
| String table | One array of 1 to 32 strings, with a constant index mask below its length | Read UTF-16 lengths. A supported concatenation followed by `length` adds lengths without building the string. |

For a nonperiodic projection, the first invalid row ends the prefix before that row. For a
periodic projection, failure anywhere in the table rejects the batch. A getter, inherited
field or conversion therefore remains available to ordinary dispatch.

`Decoder.rows` handles a dense array iterator at `iter_next`. It locates the source and next
index below the [register bound](../005-register-stack/README.md), not at fixed local slots.
Only the back edge polls. A successful prefix saves the next index, last row and result.

### Calls and writes

The decoder recognizes restricted function bodies and native identities, not method names
alone. It checks frame and stack space for eligible bytecode calls. Replacing a call with
an argument, a constant or arithmetic retains the call poll.

For numeric field updates the decoder assigns one register per distinct property address,
up to eight. Two reads through aliases then share updates. A matching store redirects
the arithmetic result to that register. No collection can intervene while the block borrows addresses.

For balanced array pushes and pops, the decoder tracks pending register numbers and checks
spare capacity. Every pop must consume a pending value and none may remain at the end.
No observer may require an intermediate array length.

A record that enters an array or Map instead needs a real object on each trip. `appendRecord`
checks capacity and the collection threshold before allocation. Only temporary calculations
precede publication. A failed prefixed string restores the heap top before the private row.

A miss leaves the current insertion to dispatch, including any required growth or retry.
Earlier publications stand. This differs from [reconstruction](../022-reconstructive-execution/README.md),
which can omit a series of objects only when their intermediate identities need not survive.

### Builtin array loops

[Array specialization](../../../src/js/array_loop.blood) resumes an existing builtin frame. It
matches pinned code, source position, slot count and loop operands. The original code runs
setup, including any result constructor. The fast path does not replace that setup.

| Form | Additional conditions | Polls per complete trip |
| --- | --- | ---: |
| `map` | Simple numeric callback, direct call method, writable result space | 7 |
| `filter` | Same, with separate source and result indices | 6 if rejected, 9 if kept |
| `reduce` | Numeric total and two-argument addition pattern | 4 |
| Sort input copy | Dense arrays, defined item and spare capacity | 9 |

A changed source length, unsupported value or insufficient fuel leaves the next trip to
the original loop. The cost includes nested calls and branches, not just the enclosing jump.

## Laws and invariants

- **Prefix.** A batch commits only consecutive complete iterations from the current head. A guard miss neither skips nor duplicates the first excluded trip.
- **Order.** A fold must preserve each observable rounding effect. Only an exact series can replace the ordered additions with a formula. A cached projection is not a cached partial sum.
- **Visibility.** Only private computations may precede a fallible publication. Published effects require a matching debit.
- **Borrow lifetime.** No borrowed field pointer or view survives movement of heap cells or a return to dispatch.
- **Progress.** Each accepted trip has positive cost. Finite fuel bounds the batch even when the index stops changing. A miss returns control without promising another successful trip.

## Alternatives

| Strategy | Benefit | Cost |
| --- | --- | --- |
| Dispatch every instruction | No decode or numeric register file | Repeats operand location and value checks throughout the loop. |
| Closed-form sum | Constant work for an exact arithmetic progression | Requires a proof that intermediate rounding cannot affect the answer and that the count respects the slice. |
| Cache a period's sum | One addition per period | Changes rounding. Caching individual terms uses up to 32 doubles and still needs one addition per trip. |

The numeric file alone occupies 2,048 bytes regardless of trip count. For $k$ trips over
$m$ operations, the general block takes order $km$ operation visits. The counter fold takes
order $k$ additions. An accepted exact series instead uses constant arithmetic work.
These estimates exclude heap growth from real records.

## Verification

| Claim | Evidence | Scope |
| --- | --- | --- |
| Fixed charge | [Lean `Register.batch`](../018-cells/lean/Execution.lean) and [mutation `extra_iteration`](../018-cells/lean/execution.mutations.json) | Proved for positive constant cost and arbitrary natural counts and fuel. It assumes the decoder chose the correct cost and trip count. |
| Numeric order and guards | [Cases](../../../tests/js/basics.js) and [replies](../../../tests/js/basics.out) | `numeric-back-edges` covers descending updates and masks. `register-field-guards` changes key order, inserts a getter and exercises inheritance and conversion. `register-string-length` includes a nonstring. |
| Whole-prefix accounting | [Simulation `loopFuel`](../../../src/apps/js_sim/sim.blood) | Compares reports and fuel across slices 1, 0 and 503 for insertions, deletions, balanced stack operations and an array pipeline. It also covers scaled sums, squares on both sides of the exactness bound and a getter that changes the next element. |
| Workload cost | [Session workloads](../../../src/apps/bench/sessions.blood) and [driver](../../../src/apps/bench/metrics.blood) | `session-numeric` and `session-objects` measure whole processes. Reuse of a prepared module also affects repeated runs. The timings do not isolate decoding. |

```sh
# Compare model arithmetic, concrete replies and process costs.
LEAN="$(command -v lean)" repo run proofs
repo run test:js:cells
repo run sim
bench/programs.sh /tmp/programs cells
/tmp/programs/bench cells --zembed /tmp/programs/zembed-cell --filter session-numeric --rounds 12
```

## References

- [Back-edge admission](../../../src/js/run/run.blood) and [block decoder](../../../src/js/loop/loop.blood): `decode`, `foldSeries`, `reduce`, `Projection`, `Leaf`
- [Array code](../../../src/builtins.js) and [specialized bodies](../../../src/js/array_loop.blood)
- [Transient tiering](../014-transient-tiering/README.md) and [reconstructive execution](../022-reconstructive-execution/README.md)

### Research

[Fuel and rounding constraints on closed-form loop sums](research/README.md)

[Specs](../../README.md)
