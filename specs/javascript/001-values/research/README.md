# NaN payloads at the boundary between numbers and heap references

A typed array can hold any 64 bits. Zembed also uses one 64-bit word for a JavaScript value.
If a floating-point load copied every bit unchanged, a numeric NaN could look like an object
reference to the collector.

## Canonicalize the number, preserve the buffer

A separate tag per value removes the collision but enlarges every register and element.
Reserving some NaN patterns keeps a single word per value. The cost is a rule at every
entry point for numbers, including loads from a buffer that another view can inspect.

The engine maps numeric NaNs to one pattern outside the tag range. It leaves the source
bytes alone. Rewriting the buffer instead would change what a second integer view reads.
Normalizing both signs of zero would also go too far: `Object.is` distinguishes them.

Reference payloads hold offsets, so a host can move the arena without changing each word.
A collection that moves an individual object still needs to repair its references.

## Evidence

The [word layout](../../../../src/heap.zig) reserves the prefix `0xFFF9`. Its exponent bits
are all ones and its fraction cannot be zero. This excludes finite numbers and infinities.
The canonical NaN starts with `0x7FF8`, so it cannot intersect that prefix either.

Compare the [typed array case](../../../../tests/js/typed.js#L76) with the
[map case](../../../../tests/js/builtins.js#L133). Run `zig build jsdiff -Djscase=typed-methods`
and `zig build jsdiff -Djscase=map-many-keys`. A sorted floating array preserves negative
zero, while a Map treats both zeros as one key. Neither case enumerates all NaN payloads.
