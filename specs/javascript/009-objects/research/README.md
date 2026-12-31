# Constant-space lookup for consecutive numeric properties

A plain object can acquire thousands of keys in the order `0`, `1`, `2` and so on. A
linear search for each successive key repeatedly crosses the same entries. Replacing the
object with an array would change the meaning of `length` and property descriptors.

Deleting the first property moves every numeric key one slot left without
changing the value of `o[2]`.

```text
Plain object o: insert "tag", then keys "0" through "63" with o[i] = i

Table slot          0       1       2       3       4      ...    64
Before deletion   "tag"    "0"     "1"     "2"     "3"     ...   "63"
                            ^               ^
                            first = 1       o[2] at 1 + 2 = 3

delete o.tag  -->  close the gap and discard the old run

Table slot          0       1       2       3       4      ...    63
After deletion     "0"     "1"     "2"     "3"     "4"     ...   "63"
                    ^               ^       ^
                    first = 0       |       stale slot 3 would return 3
                                    +-- 0 + 2 = 2 still returns 2
```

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
on the first lookup after deletion. Inspect [property storage](https://github.com/wevm/zembed/blob/v0.46.1/src/vm.zig) for the
fallback when the cache no longer applies.

### A successful lookup can still allocate too much

In a sort of 100,000 distinct objects, a cache keyed by object and property missed on every
new object. A property slot can repeat across those objects even when their identities differ.
Checking the key at the predicted slot lets unrelated objects share a prediction safely.

The predecessor also put small property tables inside their owners. A three-field literal
then took 96 bytes instead of 64 + 80 bytes. Hidden classes could also share keys and flags,
but would have required changes across the 63 property readers. That was a design tradeoff,
not a measured loss for hidden classes.

Moving the owner now moves its table. Skipping the [collector repair](https://github.com/wevm/zembed/blob/v0.46.1/src/gc.zig#L479-L498)
corrupted a switch value in simulation. The combined layout, index and reservation changes
reduced peak memory from 48.7 to 27.8 MB on the object workload. The Zjs record does not
isolate layout alone (`c4c08d96`, `DECISIONS.md`, lines 127–157 and 406–435).

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L102-L117
