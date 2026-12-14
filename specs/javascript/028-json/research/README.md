# Repeated JSON parses need fresh nested objects

Parsing `[{"a":[]}]` twice produces two arrays. Creating a new outer array on each call
still permits a bug: pushing a value into the first inner array changes the second result
if both parses reused the inner array.

Push 7 into `first[0].a`. Only the fresh allocation keeps the second inner array empty.

```text
                 Input: [{"a":[]}]
                         |
              reuse construction steps
              array -> object -> array
                         |
           +-------------+-------------+
           |                           |
      Fresh containers           Shared inner array (wrong)

 first[0].a ---> [7]             first[0].a ---+
                                               +--> [7]
second[0].a ---> []             second[0].a ---+

 second[0].a.length = 0          second[0].a.length = 1
```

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

### A second walk is safe only before observable work

The predecessor wrote narrow output directly into unused heap space. It could abandon the
bytes on a wide character. An array hole was different: reading an inherited element could
allocate inside the same space. Removing the hole fallback broke the simulation's heap bound.

Place an object with a counting getter for `x` before `"Ā"` in an array. Return the new
count from the getter. Native Zembed `4bb5d02` and Node 26.13.1 both wrote `[{"x":1},"Ā"]`
with one invocation. A speculative walk through the getter followed by a restart could write 2.

The Zjs round-trip workload took 86.8 then 65.1 ms across two interleaved five-round runs.
The build also changed parsing. A separate first-unit check for index keys yielded 36.4
versus 36.6 ms over 40 runs. The author dropped that check (`c4c08d96`, `DECISIONS.md`,
lines 127–157 and 246–269).

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L215-L216
