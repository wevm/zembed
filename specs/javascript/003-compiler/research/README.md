# Grammar selection for ambiguous JavaScript and TypeScript expressions

Both grammars accept `f<T>(42)`. JavaScript compares `f` with `T`, then compares the boolean
result with `42`. TypeScript can interpret `T` as a type argument and call `f` with `42`.
Neither parser needs to report an error.

A parser that tries TypeScript only after JavaScript fails will silently choose the comparisons.
Zembed takes the grammar from the caller before it parses the expression.

With `const f = x => x` and `const T = 0`, the two parses even return
different types of values.

```text
                         f<T>(42)
                            |
             +--------------+--------------+
             |                             |
         JavaScript                   TypeScript
             |                             |
       (f < T) > 42                 erase type list <T>
             |                             |
         false > 42                     f(42)
             |                             |
             v                             v
        false (0 > 42)                42 (number)

Wrong for typed input: try JavaScript first -> success -> skip erasure
```

Keep original source offsets for diagnostics. Reject syntax that needs runtime code generation
rather than silently deleting a side effect. A full compiler makes sense when those runtime
features justify a separate transformation and source map.

## Repeated comparisons can exhaust the parser's work budget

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

In a chain with 32 ambiguous openers, rescanning every remaining opener can visit them
32 + 31 + … + 1 = 528 times. That count illustrates the repeated work. It does not count
actual tokens. Saving an impossible interval allows one negative result to serve many positions.

An independent eraser could also avoid repeated work. It would have to distinguish a
declaration from a runtime expression before discarding a computed key. The [parser study][parity]
instead reused the grammar's continuations. One early build actually ran a computed `declare`
key. Comparing just the final expression would miss a side effect from that key.

The [parity experiment][parity] compared seeds 0 through 1,999,999 with TypeScript 6.0.3,
including fuel and tool requests. A nested return arrow and computed declaration key exposed
mistakes in earlier versions. Generated matches cover this erasure grammar, not type checking.

[scan]: https://github.com/wevm/zembed/commit/0fc5937bb14018d15d84613494972281b9a9c64d
[parity]: https://github.com/wevm/zembed/commit/94c6bb84af9d95531291da055b32fb4d0bf5e3ed
