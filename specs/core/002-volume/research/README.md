# Lost updates from revision checks at read completion

A writer reads `A` to append `C`. Before the bytes arrive, a peer commits `AB`. If the
driver labels `A` with the revision of `AB`, the writer can commit `AC` and lose `B`.
The revision check succeeds.

The proposed volume checks the revision from lookup, not delivery.

```text
Time          Writer appends C                       Live file
  |           select blob A at revision 1            A    (rev 1)
  |           wait for bytes          peer adds B -> AB   (rev 2)
  v           receive A, build AC
                         |
             Which revision goes with A?
                         |
  Worker experiment      +-- delivery: 2 matches 2 --> store AC (B lost)
                         |
  Proposed volume        +-- lookup:   1 differs   --> refuse AC
                                                           |
                                    read AB, add C <-------+
                                           |
                                           +---------> store ABC
```

## Separate intent from observation

Serializing every request behind a remote read avoids the race but blocks unrelated work.
The proposed volume instead selects a blob and its revision together at lookup. The driver
can fetch that blob later without changing the revision it reports.

A conflict has different consequences for two writers. An edit conditional on `A` must keep
the caller's original guard. After a definite refusal, an append can apply `C` to the new
end of `AB` because the caller specified only the suffix.

An atomic append at the provider can remove the read entirely. It still needs a receipt
to distinguish a lost acknowledgment from a failed append. The [store](../../005-store/research/)
cannot make that decision on the provider's behalf.

## Evidence

### The worker lost `B` only when the pause followed blob selection

Seed `A` and reopen with an empty cache. Start an append of `C`. Pause the first blob read,
append `B` through the same worker, observe `AB`, then release the paused read. Open the
workspace afresh to check persistence independently of the worker cache.

| Pause in the native worker experiment | Shell redirect | Direct append |
| --- | --- | --- |
| Before selecting the blob | `ABC` | `ABC` |
| After selecting the blob | `AC` | `AC` |

The second schedule returned `A` late. Sampling the latest revision at delivery lets `AC`
replace `AB` with a valid comparison against the wrong revision. This was an external worker
experiment, not a result from the proposed filesystem.

### The original guard must survive a reload

A draft model caught the first race but allowed an edit to reload at revision 2 and replace
the caller's revision 1. Refusing the new revision also violated the draft invariant.
The [model](../tla/Volume.tla) now distinguishes the caller's guard from the worker's observation.

Run [the worker probe](../README.md#verification) in both host directions. Seed 5 exposes a
missing comparison, seed 0 a guessed outcome and seed 16 a repeated dispatch. The 26 schedules
exercise a SQLite driver and real cells, not a distributed volume.
