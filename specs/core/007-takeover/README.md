# 007. Takeover and receipts

**One stored head holds a machine's private files, edit receipts and network receipts, and each claim of it raises an owner generation.**

The [durable store](../005-store/README.md) selects the head by compare and exchange. This
chapter covers what that head records about owners and effects. Shell and Python scripts
commit through the same head, so one token fences them too
([009](../009-durability/README.md#scripts-on-a-store)). The invocation tree joins it later.

## Motivation

A driver can die after a request leaves and before its reply is saved. A new owner must
neither send that request again nor guess its outcome. An owner that lost the head must
stop committing, even while it still runs.

Before this chapter, network receipts lived under a second head with its own token. A
fenced owner reloaded that head and kept claiming hops after a takeover. Files and receipts
also committed in separate exchanges, so no single token ordered them.

## Design

### One head

The `ZFS2` head appends the journal to the private file head. One exchange commits a file
change, an edit receipt or a network receipt, and one token fences all three.

```text
ZFS2 head, at most 4 KiB, under one HMAC-SHA256
+------+---------+---------+------------+----------+------+
| ZFS2 | binding | machine | generation | revision | root |
+------+---------+---------+------------+----------+------+
| claims | chains with a root | legacy chains | root of each chain |
+--------+--------------------+---------------+--------------------+
| edit receipt slots, 76 bytes each                     | MAC |
+-------------------------------------------------------+-----+
```

The journal hashes each effect into one of 32 chains. Each entry is an immutable JSON block
that names the previous entry of its chain, newest first. A claim adds one entry, and a reply
or a reconciliation adds at most one more.

A new owner reads a `ZFS1` head and writes `ZFS2` with its first commit. It adopts the roots
of the legacy journal head at `"\0net:" ++ hex(sha256(id))`. Legacy entries keep naming each
other under that ID, so the reader switches IDs at the roots the head marks.

### Owner generations

Creation writes generation 1. Each restore claims the head at the next generation. The
generation separates owners in the data. The token, which changes with every commit, fences
them in time.

| Identity | Changes on | Used for |
| --- | --- | --- |
| Effect ID | Never | `sha256(run \n sequence \n hop)`, the receipt's key |
| Generation | Each claim of the head | The claimant recorded in each receipt |
| Store token | Each commit | Fencing every write of an earlier owner |

An effect ID never includes a generation. A new owner therefore finds every receipt an
earlier owner wrote, and a rerun of the same named run reaches the same keys.

### Claims, replies and reconciliation

[`src/files/takeover.zig`](../../../src/files/takeover.zig) decides, and the journal acts.

| Newest receipt | Claim | Reconcile by the live owner | Reconcile by a newer owner |
| --- | --- | --- | --- |
| None | `fresh`: commit a claim, then send once | `not-found` | `not-found` |
| Claimed, no reply | `uncertain`: never send | `denied` | Save the evidence |
| Saved | The saved reply | `already-exists` | `already-exists` |
| Released | `fresh` | `already-exists` | `already-exists` |

A hop goes out only after its claim commits with `stored`. A lost commit reply or a takeover
keeps the hop at home. A fenced owner's guest reads `OwnershipLost`.

Reconciliation takes evidence from outside the runtime, such as the provider's request log.
A reply saves the outcome for every rerun. Evidence that the request never arrived releases
the hop, and only then may a run send it again. The runtime never infers either outcome.

```ts
// A new owner settles what a crashed owner left uncertain.
await using runtime = await Runtime.restore({ store, tools: [network({ transport })] })
for (const hop of await runtime.net.uncertain())
  await runtime.net.reconcile(hop.id, await provider.lookup(hop.url))
```

The live owner may still finish its own claim, so `uncertain` omits it and `reconcile`
refuses it. A host settles it from a new owner after takeover.

## Laws and invariants

G1 to G6 constrain one machine under serialized exchanges. They assume a surviving store,
unique tokens and a host whose evidence is true. They make no progress guarantee.

- **G1. No owner below the head's generation commits.** Inv `Fenced`. Mutation `spec:reload`, `code:reload_token`. Test `sim:store`, `blood:sdk/store_sim_tests#owners of one machine answer as their receipts and claims say: seeds 0 to 24`.
- **G2. Each takeover raises the generation above every live owner's.** Inv `Rising`. Mutation `spec:reuse`, `code:same_generation`. Test `sim:store`, `blood:files/takeover_tests#the shipped takeover decisions follow each edge of the packet`.
- **G3. A request leaves at most once until evidence releases it.** Inv `Once`. Mutation `spec:resend`, `code:resend_unsaved`. Test `sim:store`, `blood:files/takeover_tests#the shipped takeover decisions follow each edge of the packet`.
- **G4. A claim of a saved hop returns the saved reply.** Inv `Answered`. Mutation `spec:hide`, `code:hide_saved`. Test `sim:store`, `blood:files/takeover_tests#the shipped takeover decisions follow each edge of the packet`.
- **G5. Evidence settles only a hop whose claimant a takeover fenced.** Inv `Settled`. Mutation `spec:live`, `code:reconcile_live`. Test `sim:store`, `blood:files/takeover_tests#the shipped takeover decisions answer each receipt as the packet does`.
- **G6. Every request that left keeps a receipt the head's owner reads.** Inv `Kept`. Mutation `spec:rekey`, `code:claimant_scoped`. Test `sim:store`, `blood:sdk/store_sim_tests#owners of one machine answer as their receipts and claims say: seeds 0 to 24`.

## Alternatives

A journal under its own head would need its own fence. Copying the file head's token into
it still left two exchanges per hop, and a reload between them reopened the race. One head
costs 1,036 bytes of the 4 KiB head for 32 chain roots.

Folding the generation into the effect ID would fence old receipts as well. A new owner
would then miss every claim and send each uncertain hop again. Keeping the two apart lets
the key stay stable while the claimant changes.

Letting the live owner reconcile its own claim would race with a reply still in flight.
Requiring a takeover first means the claimant can no longer commit.

## Verification

[Takeover.tla](tla/Takeover.tla) models two processes, takeovers, crashes before dispatch,
after send and after receipt, file commits, claims, sends, replies and true evidence.

| Config | Bounds | Result |
| --- | --- | --- |
| `takeover` | 2 processes, 1 effect, generation 3, token 6 | 3,081 states, no violation |
| `takeover-deep` | 2 processes, 2 effects, generation 4, token 8 | 326,132 states, no violation |

Seven faults violate their laws, and three witnesses reach a takeover after a send, a
settlement by evidence and a resend after release. The [lab](../../../tests/labs/takeover_lab.zig)
asks `takeover.zig` at every edge and state of the `takeover-lab` graph.

[`tests/sim/store.zig`](../../../tests/sim/store.zig) drives the Zig SDK over a memory store,
one schedule per seed. It kills owners before dispatch, after send and after receipt, keeps
fenced owners running, interleaves file commits and settles hops from the transport's log.

```sh
# Model-check the packet, walk its lab, check traceability and run the store sim.
zig build spec lab trace -Dpackets=takeover -Dtla2tools="$TLA2TOOLS_JAR"
zig build mutate -Dpackets=takeover -Dtla2tools="$TLA2TOOLS_JAR"
zig build sim
```

## References

- [Durable store](../005-store/README.md) and [handoff](../004-handoff/README.md)
- [The journal](../../../src/sdk/journal.zig) and [the head codec](../../../src/files/storage.zig)

### Prior art

- [RFC 8881 §2.10.6.5](https://www.rfc-editor.org/rfc/rfc8881.html#section-2.10.6.5) stores a persistent session's reply atomically with its operation, as a claim and its reply share the head.
- [Kleppmann, How to do distributed locking](https://martin.kleppmann.com/2016/02/08/how-to-do-distributed-locking.html) fences a stale lock holder with a rising token, as the generation separates owners.

[Specs](../../README.md)
