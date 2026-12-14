# PY-006. Imports

**An import binds a compiled module or reads source through the caller's file view.**

## Motivation

A cold import can suspend after earlier effects. Loading the caller again would repeat them.

## Design

```text
module name -> built-in or selected package -> module value
            -> initialized guest module    -> cached namespace
            -> private source request      -> new frame -> namespace
```

`sys` supplies arguments, standard streams and exit. The library supplies operations from `json`, `math` and `statistics`.
Optional packages require explicit selection. Dotted imports require aliases. No import loads a host extension.

## Laws and invariants

One invocation admits 32 module slots including the main module. Repeated successful imports share initialization. An unfinished module rejects reentry.

## Alternatives

Host import paths could select code outside the workspace and differ across targets.

## Verification

The [delayed import](../../../tests/python/run.ts) appends before and inside an import and checks both markers after two imports.

## References

[Module dispatch](../../../src/python/calls.zig)

### Prior art

[Module caching](https://docs.python.org/3.13/reference/import.html#the-module-cache) explains why subsequent imports reuse the namespace.
