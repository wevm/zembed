# Guard failure partway through a property chain

In `a.b.c.d`, the first two reads may find ordinary data while the last invokes a getter.
Returning to the start of the expression repeats work. Skipping directly to the next
instruction misses the getter. The useful boundary is the first unresolved read.

Here the getter returns `this.n` and increments a counter on each call.

```text
Expression       a.b.c.d
                   | | |
Native reads       b | |    data -> object B
                     c |    data -> object C, with n = 9
                       d    getter, so the data guard fails
                       |
                       v
Frame at handoff    next instruction: read d
                    live receiver:    C
                       |
                       v
Ordinary dispatch   call getter with this = C -> 9, counter: 0 -> 1

Restart at b     -> read b and c twice before calling the getter
Skip past d      -> never call the getter, counter stays at 0
```

## Materialize the receiver at the first miss

The native loop can carry an intermediate receiver locally while each guard succeeds. At a
miss it must expose the current receiver and instruction to ordinary dispatch. This removes
intermediate transfers on the common path without duplicating every property rule.

A shared slow path also keeps allocation and conversion behavior consistent across hosts.
The cost is an extra transition when guards fail frequently. A site that alternates shapes
can spend more time testing assumptions than a single-shape profile suggests.

This distinction matters when comparing engines. A register layout determines where values
live. The number of dispatches depends on how many operations the interpreter can combine.
Whole-engine timing cannot separate those effects.

## Evidence

The [historical profile][record] counted 491,522 field misses across two calls of `j1-4shape`
and five across two calls of `j1-1shape`. Mixing the field count into the index hash targeted
that collision. These counts describe the original workloads, not a general miss rate.

Inspect [native dispatch](https://github.com/wevm/zembed/blob/v0.46.1/src/run.zig) and run `zig build jsdiff -Djscase=register-leaf-guards`.
The [case](../../../../tests/js/basics.js#L89) replaces an inherited method with a getter and
records 409 reads. It checks observable fallback, not the number of native dispatches.

### Inlining a call slowed a loop that did not need it

The predecessor moved ordinary native calls into fast dispatch. Inlining the helper there
slowed `cpu-loop` by 15%. Bypassing the special-call and proxy checks showed no gain either.
Keeping the helper out of line retained the cheaper path without expanding the dispatch body.
The profile does not establish which hardware effect caused the slowdown.

Method lookup required a separate experiment. A slot can still exist after another key moves
into it. A prototype can still exist after a receiver shadows its method. Removing one guard
at a time failed [site-shadow, site-proto, site-getter and site-moved](../../../../tests/js/properties.js).
The cases separate invalidation by mutation from invalidation by collection.

The Zjs record (`c4c08d96`, `DECISIONS.md`, lines 190–218 and 406–435) also reports 10 kB
of jump tables from replicated dispatch. Sharing dispatch in size builds traded independent
branch sites for fewer bytes. The native timing cannot rank the Wasm versions.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L205-L223
