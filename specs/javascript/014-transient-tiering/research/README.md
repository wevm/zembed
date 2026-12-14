# Portable checkpoints without serialized optimization state

A native host learns that a method comes from a particular prototype. A Wasm host restores
the cell after that lookup. Must it rebuild the native cache before it can execute the next
instruction?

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

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L205-L223
