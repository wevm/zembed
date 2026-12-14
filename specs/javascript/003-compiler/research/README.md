# The same tokens can mean a comparison or a call

**Let the caller select the grammar before parsing.** TypeScript can erase syntax without
changing the runtime. It cannot decide whether a valid JavaScript comparison was meant as
a typed call. Falling back to another grammar only on failure misses that ambiguity.

Keep original source offsets for diagnostics. Reject syntax that needs runtime code generation
rather than silently deleting a side effect. A full compiler makes sense when those runtime
features justify a separate transformation and source map.

## Bound unsuccessful speculation

A chain of comparisons can force the parser to revisit the same suffix for every `<`.
Remember impossible openers with two offsets. Scan at most 1,024 bytes in each direction.
Leave uncertain delimiters to the grammar. Raising the work limit would preserve the repeated
scan and move its failure to longer inputs.

## Evidence

In `const f = x=>x, T=1; text(f<T>(42))`, JavaScript performs two comparisons and prints
`false`. TypeScript erases a type argument and prints `42`. The [migration case](../../../../tests/migration/typescript.mjs#L121-L127)
alternates modes on the native host and checks both on Wasm.

At [0fc5937][scan], 180 comparisons exhausted the old token budget. For 32 comparisons,
typed time divided by plain time fell from 7.011 to 1.056 in `zig build type-latency`.

The [parity experiment][parity] compared seeds 0 through 1,999,999 with TypeScript 6.0.3,
including fuel and tool requests. A nested return arrow and computed declaration key exposed
mistakes in earlier versions. Generated matches cover this erasure grammar, not type checking.

[scan]: https://github.com/wevm/zembed/commit/0fc5937bb14018d15d84613494972281b9a9c64d
[parity]: https://github.com/wevm/zembed/commit/94c6bb84af9d95531291da055b32fb4d0bf5e3ed
