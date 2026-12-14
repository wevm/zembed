# A revision belongs to the bytes at lookup

**A file operation needs a stable view from lookup to commit.** The agent may review one
version while another program writes the next. The review describes the bytes the agent
read, even if the storage driver learns about a newer revision before returning them.

## Separate intent from observation

Serializing every request behind a remote read avoids interference but blocks unrelated
work. Checking the latest revision only when bytes arrive keeps the worker busy at the
cost of certifying stale data. Neither approach distinguishes a review from an append.

Select bytes and revision together. A content-addressed backend can fetch the selected blob
later. A guarded edit keeps the caller's original revision. An append can move its suffix
to the current end after a definite refusal, since its intent does not name the old bytes.

An atomic append at the provider can remove the read entirely. It still needs a receipt
to distinguish a lost acknowledgment from a failed append. The [store](../../005-store/research/)
cannot make that decision on the provider's behalf.

## Evidence

### Moving one pause changes the result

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
