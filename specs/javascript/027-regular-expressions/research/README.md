# Reusing regular expression matches without changing captures or fuel

For the subject `a12`, the pattern `([ab])(\d+)` finds the same match for two replacement
templates. `$2:$1` writes `12:a` and `$1:$2` writes `a:12`. A cache that remembers only
which groups occur cannot distinguish these requests.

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

The [retry schedule](../../../../tests/sim/zembed.zig) compares 40 global matches on the
default heap and a 1 MiB heap. [Match.replay](../../018-cells/lean/Execution.lean) proves
the charge calculation for successful matches with sufficient budget. It assumes the right
cache entry and does not prove the matcher's choice of captures.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L175-L215
