# Equal bytes can encode distinct JavaScript string constants

The Latin-1 string `ab` occupies bytes `61 62` in hexadecimal. On a little-endian host,
the UTF-16 string `\u6261` occupies the same two bytes. One has length two and the other
length one. A compiler that merges constants by byte content alone changes property lookup.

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
[compiler](../../../../src/compiler.zig).
