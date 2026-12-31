# Reusing regular expression matches without changing captures or fuel

For the subject `a12`, the pattern `([ab])(\d+)` finds the same match for two replacement
templates. `$2:$1` writes `12:a` and `$1:$2` writes `a:12`. A cache that remembers only
which groups occur cannot distinguish these requests.

The templates copy the same two spans in opposite orders.

```text
Subject boundaries     0     1     2     3
                       |  a  |  1  |  2  |
Pattern ([ab])(\d+)    +-----+-----------+
                         $1       $2
                         |        |
Offset, length         (0, 1)   (1, 2)

Template    Group order    Copy from subject and insert ":"    Result
$2:$1       [2, 1]         "12"  +  ":"  +  "a"          -->   "12:a"
$1:$2       [1, 2]         "a"   +  ":"  +  "12"         -->   "a:12"
```

## Separate match spans from substitution order

The matcher determines which path wins and where its captures begin and end. The replacement
plan determines which spans to copy, in order and with repetitions. A plan can reuse the
same span twice or omit a capture. The subject still matters even when the pattern stays fixed.

The interpreter also exposes the cost of a successful search through the next fuel stop.
A host with a warm cache and a host that just restored a cell must agree on that stop.
Replaying spans must consume the search charge once. A retry after collection must not
charge the same successful search twice.

## Evidence

Ignoring capture order failed the [template sequence](../../../../tests/js/regexp.js#L15-L24).
Skipping the cached charge left 3,202 extra units with identical text in the
[migration experiment][record]. Run `zig build jsdiff -Djscase=regexp-ordered-groups` and
`zig build migration` to check these distinct observables.

The [retry schedule](https://github.com/wevm/zembed/blob/v0.46.1/tests/sim/zembed.zig) compares 40 global matches on the
default heap and a 1 MiB heap. [Match.replay](../../018-cells/lean/Execution.lean) proves
the charge calculation for successful matches with sufficient budget. It assumes the right
cache entry and does not prove the matcher's choice of captures.

### When can a greedy repetition discard its alternatives?

On `aa`, `/a+a/` must return one character to the final `a`. On `a1`, `/a+\d/` need
never return an `a` to the digit test. The sets are disjoint. Removing that condition
failed [regexp-first-char](../../../../tests/js/builtins.js). A lazy repetition requires a
different choice even if the same run of characters appears available.

The predecessor spent 8% of one replacement profile constructing a start set repeatedly.
Embedding the set in every compiled pattern would change images and snapshots. The
[one-entry cache](https://github.com/wevm/zembed/blob/v0.46.1/src/strings.zig#L775-L794) instead favors repeated searches
of one program. Alternating programs can evict it every time.

The combined start and run changes cut digit replacement from 2.3 to 0.9 ms per round.
An email pattern moved from 4.3 to 3.8 ms. The study took the best of nine runs with ten
rounds each (`c4c08d96`, `DECISIONS.md`, lines 159–188 and 246–269). It did not benchmark
a JIT or establish worst-case search time.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L175-L215
