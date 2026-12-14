# Guard failure partway through a property chain

In `a.b.c.d`, the first two reads may find ordinary data while the last invokes a getter.
Returning to the start of the expression repeats work. Skipping directly to the next
instruction misses the getter. The useful boundary is the first unresolved read.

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

Inspect [native dispatch](../../../../src/run.zig) and run `zig build jsdiff -Djscase=register-leaf-guards`.
The [case](../../../../tests/js/basics.js#L89) replaces an inherited method with a getter and
records 409 reads. It checks observable fallback, not the number of native dispatches.

[record]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L205-L223
