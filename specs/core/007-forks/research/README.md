# A frozen review need not copy the parent again

A branch may change while its owner reviews one replacement. Which bytes should reach the
parent? A live lookup costs less space but can publish an edit the owner never saw. Keep a
separate review and let the parent decide whether it still applies.

```text
One file at revision 7

Parent A ---- fork ----> branch B ---- freeze ----> review A to B
    |                        |                          |
    |                        +--> later C               |
    |                                                   v
    +--> still A at 7, access intact -------------> publish B at 8
    +--> changed to X and back to A at 9 ---------> conflict at 9

Rejected: read the branch at publication ---------> publish C
```

## Keep the decision separate from the copy

The review owns both byte sequences. A revision check catches the round trip through X
that a byte comparison misses. One revision per volume also rejects edits to unrelated
files. Consider per-file revisions if unrelated edits often block publication.

The SDK can reserve space for B before it changes A. One file needs no second parent
tree. Multiple files still need a place to prepare every write before publication. The
current path stages a separate volume in that case.

An in-memory transaction offers a different tradeoff. A private row can hold both values
until commit. This fits short reviews on a single connection. A reviewer who pauses or
disconnects needs a record outside that transaction.

## Evidence

The [native comparison](evidence/native.md) measures the SDK against SQLite at three fleet
sizes. At 50 sessions the median warm publication fell from 28.50 to 6.64 µs after the
single-file change. SQLite took 11.66 µs in the second series.

The [SDK record](../../../../src/sdk/forks.zig) binds the bytes to the owner. The
[volume](../../../../src/files/fork.zig) selects one write or a staged tree. The
[model](../tla/Forks.tla) separates a later edit from a frozen value.

SQLite describes [transaction lifetime](https://sqlite.org/lang_transaction.html) and
[connection-private memory databases](https://sqlite.org/inmemorydb.html). Its
[session extension](https://sqlite.org/sessionintro.html) offers general changesets.
The benchmark uses a single known row instead of that extension.
