# PY-009. A reply consumes one pending request

**The Python VM accepts exactly one matching reply per request.**

## Motivation

A delayed reply must not release the wrong continuation. A duplicate must not repeat an effect.
The host must isolate distinct VMs because request IDs identify calls within one VM.

## Design

The VM keeps the last request ID and a pending bit across suspensions.
An idle VM starts at zero. Each issue reserves the next positive `u32`.

```text
idle(id)     -- issue           --> pending(id + 1)
pending(id)  -- accept(id)      --> idle(id)
```

An issue while pending returns `Busy`, even at the last ID.
An idle VM at the last ID returns `LimitExceeded` on issue.
An unmatched or unsolicited reply returns `Stale`. All errors preserve both fields.

## Laws and invariants

The D laws cover delivery transitions. jxom approved D1–D4 on 14 December 2026.

- **D1. A pending request blocks another issue.** Inv `Exclusive`. Mutation `spec:overwrite`, `code:overwrite`. Test `lab:python`.
- **D2. IDs increase by one until exhaustion.** Inv `Fresh`. Mutation `spec:wrap`, `code:wrap`. Test `lab:python`.
- **D3. Only the pending ID can succeed.** Inv `Matches`. Mutation `spec:wrong`, `code:wrong`. Test `sim:python`.
- **D4. A reply cannot succeed twice.** Inv `Once`. Mutation `spec:duplicate`, `code:duplicate`. Test `sim:python`.

## Alternatives

A pending bit alone cannot distinguish a late reply from the next reply.
Reusing IDs after wrap would introduce the same ambiguity.

## Verification

The [model](tla/Python.tla) records the state before each call and its outcome.
TLC explores IDs and reply arguments from zero through four.
The witness reaches exhaustion after the final reply.

The [lab](../../../tests/labs/python_lab.zig) replays each edge and simulates seeded schedules.
It maps the model's ID range onto the last IDs of `u32` to exercise exhaustion.
It also starts at zero and omits the model's exhaustion calls on that path.

Run `zig build spec lab mutate trace -Dpackets=python -Dtla2tools=$JAR`.

## References

The [delivery gate](../../../src/python/delivery.zig) implements request identity for the
[interpreter](../000-overview/README.md).

### Prior art

[JSON-RPC response IDs](https://www.jsonrpc.org/specification#response_object) correlate replies
with requests. The VM also forbids reuse to exclude stale replies.
