# A store token cannot stop a late external write

**The destination must reject a stale writer or the next conflicting operation must wait.**
Head ownership, acceptance of work and the external effect can occur in three separate places.

```text
time    dispatcher          machine DB          provider DB
  |     accept append B     old owner           A
  |     pause               takeover            A
  |     new owner appends C                     AC
  v     wake old writer
              |
              +-- check only at dispatch --> append B --> ACB
              |                              stale head update fails
              |
              +-- check in provider write transaction --> reject B --> AC
                  (provider epoch advanced before wake)
```

## Pause after acceptance

Use separate SQLite databases for the machine and provider. Pause an accepted append of `B`
against `A`. Advance ownership, append `C` and wake the old dispatcher. Its head update
failed, but the provider contained `ACB`.

Repeat with the provider's epoch check inside its write transaction. Advance that epoch before
releasing the old writer. The provider retained `AC`. Checking only before dispatch leaves
the original window open. This experiment does not synchronize two independent databases.

The [cell probe](../../dst/cells.ts) also kills a dispatcher just before and after the append.
The machine sees acceptance in both cases. The file contains `A` or `AB`. Without a provider
receipt, the only safe answer in both histories is `uncertain`.

## A witness and a receipt answer different questions

In [the swap probe](../../dst/run.ts), P or Q wins at token 1. R then wins in both histories.
The visible head and token agree. Only a retained witness distinguishes a replay of P from
a conflict. Evict that witness and the answer becomes `uncertain`.

The [edit probe](../../dst/edit.ts) returns to `A` after `A`, `X`, `Y`, `A`. The original
caller or a peer wrote `X`. A retained request slot returns the caller's original success
or records a conflict. Comparing only the present revision loses a committed answer.

## Recovery needs its own capacity

Limit SQLite to one free page. A peer staged a block there. The external append succeeded,
then the reply failed with `SQLITE_FULL`. Withholding the peer write let the reply survive.
Reserve recovery space before dispatch and keep it unavailable to peers.

A lock holder queued its release on the same event loop as a synchronous waiter. A five-second
busy timeout delayed release by 5,014 ms. Immediate refusal took 0.36 ms. Both attempts succeeded
after release. This schedule tests progress, not typical latency.

Run the [store probes](../../README.md#verification) separately from provider acceptance tests.
A provider with atomic conditional writes and durable receipts can support stronger recovery.
A lease timeout alone cannot establish either property.
