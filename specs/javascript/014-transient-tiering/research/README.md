# Portable checkpoints without serialized optimization state

A native host learns that a method comes from a particular prototype. A Wasm host restores
the cell after that lookup. Must it rebuild the native cache before it can execute the next
instruction?

After the pause, a new method on the middle prototype hides the old one.

```text
Native host: x.m() adds 1 to n

    x {} ---> middle {} ---> base {m: add 1}
                              ^
    lookup hint --------------+   n: 0 -> 1

    snapshot keeps: n = 1, next instruction, remaining fuel, heap
             drops: lookup hint

Wasm host: resume, set middle.m to add 10, then call x.m()

    x {} ---> middle {m: add 10} ---> base {m: add 1}
              ^                       ^
    lookup ---+                       |
    reuse the first method blindly ---+

    First match wins: 1 + 10 = 11     Stale method: 1 + 1 = 2
```

## Discard the shortcut and preserve its effects

Saving the optimized block would avoid another warmup, but a reader would need to understand
the writer's handlers and validate every assumption. Saving the original program alone also
fails if the optimization already changed a local or consumed fuel.

Zembed commits progress to the ordinary frame and treats optimized blocks as disposable.
The next hot path can specialize again from the current bindings. A short slice may end
before that work pays off, which limits the value of specialization on frequently moved cells.

Even without migration, a prototype edit can invalidate a method lookup. A guard must cover
the intermediate links where a new property could shadow the old one. Retaining a pointer
to the original method proves nothing about the next lookup.

## Evidence

In the [prototype experiment][record], ignoring a new intermediate method changed `[1,41,2]`
to `[1,2,3]`. Run `zig build jsdiff -Djscase=generator-method-shadow` for the
[case](../../../../tests/js/generators.js). [Lookup.hit](../../018-cells/lean/Execution.lean)
assumes ordinary empty links. It cannot justify skipping an accessor.

Run `zig build migration` to compare [native and WASI resumes](../../../../tests/migration/check.mjs)
with uninterrupted runs. The comparison checks remaining fuel as well as output. It covers
the selected stops, not every possible change of tier.

### Portable dispatch did not require scalar loops

The Rust host's freestanding Wasm build omitted the native dispatch loop to save space.
That also removed access to the register loop. A Nanocode comparison of 20 loops of 500,000
iterations took 1,796.90 ms against 507.85 ms for djs, despite wins on eleven other cases.

The [targeted change](https://github.com/wevm/zembed/commit/6b20398b0d62395dd59f10aa8ec505f1b1697391)
invoked the register loop at hot backward jumps without linking native dispatch. A subsequent
comparison took 197.5 ms against 511.2 ms. The raw benchmark module grew from 1,472,759
to 1,502,962 bytes. The standalone WASI cell used a different build path.

The development study used 15 rounds including Node startup and compilation. The two djs
controls differ. These runs compare complete processes, not instruction throughput or the
size of the distributed application. The Rust example also checked a fuel stop after restore.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L205-L223
