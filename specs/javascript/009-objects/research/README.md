# Constant-space lookup for consecutive numeric properties

A plain object can acquire thousands of keys in the order `0`, `1`, `2` and so on. A
linear search for each successive key repeatedly crosses the same entries. Replacing the
object with an array would change the meaning of `length` and property descriptors.

## Treat insertion order as a disposable index

Consecutive keys at the end of a property table have predictable positions. A small cache
can describe that run without a second table of keys. The advantage disappears when keys
arrive out of order or lookups alternate between unrelated objects.

Deletion tests the assumption. Removing one entry can shift the rest while leaving the
object itself unchanged. The engine must discard the shortcut when the run moves. Symbols
and strings such as `01` cannot stand in for canonical indices.

A general index would suit scattered keys better. It would also grow with each object and
require maintenance during mutation and collection.

## Evidence

The [original probe][record] used a Test262 helper that wrote 10,000 numeric keys. The
`copyWithin/coerced-values-end-detached.js` worker took 15.77 s at `c39d9fb`. Three runs
with the suffix cache took 1.005, 0.963 and 1.047 s. This measures a particular harness setup.

Run `zig build jsdiff -Djscase=numeric-property-shift`. The [case](../../../../tests/js/objects.js)
mixes indices, aliases and symbols. Removing invalidation in `deleteOwn` stopped execution
on the first lookup after deletion. Inspect [property storage](../../../../src/vm.zig) for the
fallback when the cache no longer applies.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L102-L117
