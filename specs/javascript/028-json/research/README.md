# Repeated JSON parses need fresh nested objects

Parsing `[{"a":[]}]` twice produces two arrays. Creating a new outer array on each call
still permits a bug: pushing a value into the first inner array changes the second result
if both parses reused the inner array.

## Cache recognition and reconstruct identity

The input determines where each container ends and whether it represents an object or an
array. A compact sequence of construction steps can retain those decisions. Replaying the
steps allocates every mutable container again, even an empty one.

Some distinctions survive even when no objects occur. The JSON tokens `0` and `-0` compare
equal with `===`, but their reciprocals have opposite signs. An integer shortcut that applies
the sign before conversion to floating point loses that distinction.

Serialization has a different constraint. A getter can change the next property or count
its own invocations. Running the getter once to size the output and again to fill it can
produce a different document. Repeated input bytes justify reuse in the parser alone.

## Evidence

The [independence case](../../../../tests/js/json.js#L17-L30) changes a nested length in one
result and a property in the other. Substituting an object for an empty array
[failed the comparison][record]. Run `zig build jsdiff -Djscase=json-parse-independence`.
The output detects an incorrect replay but cannot establish that a cache hit occurred.

Run `zig build jsdiff -Djscase=json-integer-array` for signed zero and malformed tails.
The [replies](../../../../tests/js/json.out) also record callback order in
`json-stringify-replacer-calls`. Neither check measures parser throughput.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L215-L216
