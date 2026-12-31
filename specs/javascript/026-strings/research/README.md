# Equal bytes can encode distinct JavaScript string constants

The Latin-1 string `ab` occupies bytes `61 62` in hexadecimal. On a little-endian host,
the UTF-16 string `\u6261` occupies the same two bytes. One has length two and the other
length one. A compiler that merges constants by byte content alone changes property lookup.

The width determines the code unit boundaries and thus the key in `pair`.

```text
pair = { ab: 1, "\u6261": 2 }

Payload bytes (hex)      61     62       Little-endian storage
                      +------+------+
One byte per unit     |  61  |  62  | -> U+0061 U+0062 -> "ab"
                      +------+------+                     |
                                                          v
                                                    pair.ab -> 1
                      +-------------+
Two bytes per unit    |  61     62  | -> U+6261 -> "\u6261"
                      +-------------+               |
                                                    v
                                              pair["\u6261"] -> 2
```

## Include the code unit width in the lookup

Function names, local names and literals often repeat across a compilation. They can share
immutable text without sharing any object that uses it. Keeping separate lookup domains for
narrow and wide text avoids decoding on each comparison.

This choice may miss equal text in different representations. Missing a match costs space.
Accepting a false match can merge two keys in the same object. A table scoped to compilation
also avoids treating an old heap address as valid after a restart.

## Evidence

The predecessor engine counted 5,825 repeats among 7,217 realm strings, including 405 copies
of `undefined`. Sharing reduced the realm heap from 657,296 to 490,368 bytes and the compressed
image from 247,693 to 195,679 bytes (`c4c08d96`, `DECISIONS.md`, lines 534–540).
Those sizes describe that realm, not the current library images.

The same record reports that merging the two lookup domains changed `\u6261` to `ab`.
Run `zig build jsdiff -Djscase=shared-string-constants` for the
[two-key object and function names](../../../../tests/js/basics.js#L256-L263).
The case checks the visible strings and keys. It cannot count allocations in the
[compiler](https://github.com/wevm/zembed/blob/v0.46.1/src/compiler.zig).

### One common byte makes a poor search filter

Searching a list of padded numbers for `049999` illustrates a different use of narrow text.
A first-byte scan stops at nearly every leading zero. The [search](https://github.com/wevm/zembed/blob/v0.46.1/src/strings.zig)
tests both ends together and checks the middle only for surviving candidates. Searching a
run of zeros for `00100` still admits almost every start.

The Zjs experiment paired that filter with a scan that returns unchanged ASCII text without
copying. Twenty rounds of uppercasing and searching 350 KB took 47.7 then 18.0 ms. The
combined result cannot identify the faster of the two changes.

On baseline Wasm, lowering vectors without vector registers added 1.7 KB. The predecessor
kept scalar code there. Removing the scalar tail on vector targets failed `find-lanes`
(`c4c08d96`, `DECISIONS.md`, lines 190–218). A benchmark of aligned lengths alone would
miss the last possible match.
