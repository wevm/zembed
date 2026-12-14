# PY-008. Outcomes

**A run returns separate text streams and an exit code, or stops for an outstanding request.**

## Motivation

The host must distinguish guest exceptions, admission failures and lost execution state.

## Design

```text
running -> paused | request | done(stdout, stderr, code)
request -> matching reply -> running
```

The nearest handler restores operand and context depths. Unhandled guest errors append a class name and exit with code 1.
An integer `sys.exit` selects its low byte. Limits and uncertainty bypass guest handlers.

## Laws and invariants

Each SDK requires a 5 MiB allowance for the interpreter and bridge. Native frames borrow arena pointers. Only live machines can resume.
Refuse durable admission and never reconstruct lost state by running source again.

`ZJOB0002` cannot encode a Python continuation or a pending file request. A live request ID identifies a reply only within one invocation.

Any portable format must version its pointer-free payload and bind immutable source, tenant, workspace, program version, grants, ceilings and charges.
The journal must match job, invocation, operation, path and data before accepting a receipt.
An intent without a matching receipt remains uncertain. Never redispatch or fork that intent.

## Alternatives

Class names preserve failure categories without full tracebacks. A portable image would also need object identity, instruction references and pending host receipts.

## Verification

Run `zig build python wasm-python` and `node tests/python/run.ts` with CPython 3.13.5.
The suite compares exception classes and rejects orphan replies after process loss. It does not establish durable recovery.

## References

[Bridge](../../../src/python/bridge.zig) and [command host](../../../src/python/main.zig)

### Prior art

[Exit status](https://docs.python.org/3.13/library/sys.html#sys.exit) distinguishes integer codes from text diagnostics.
