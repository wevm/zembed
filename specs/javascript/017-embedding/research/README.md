# The gap between a tool effect and its receipt

A cell asks a host to append `42` to a file. The host exits before returning the result.
The same waiting cell can describe two histories: the append never ran, or it ran and the
reply disappeared. No inspection of the cell alone can distinguish them.

Both crashes leave call `7` open, but only one retry duplicates the write.

```text
Cell: waiting for call 7, append "42" to an empty file
                         |
Host receives call 7 ----+
                         |
                         +--> crash before write      file: ""
                         |
                         +--> write, then crash       file: "42"

After thaw                First history     Second history
-----------------------   ---------------   ---------------
Cell reports              waiting for 7     waiting for 7
Host has no receipt       outcome unknown   outcome unknown
Blind append              "42"              "4242" (duplicate)

With a durable success receipt for 7:
  host reads receipt -> settles call 7 -> cell resumes, no new write
```

## Keep the external outcome with the host

Restoring a call ID lets a replacement driver deliver a recorded result to the right waiter.
It does not authorize a second append. A durable receipt lets the host answer without running
the tool again. If the effect and receipt commit separately, a gap remains between them.

A destination that records the operation ID with its write can close that gap. Otherwise
the host may need to report uncertainty. Replacing the file with an expected final value
would discard any intervening edit.

Output crosses another boundary. A checkpoint taken before delivery can survive a crash
after delivery. A recipient that requires one visible result needs its own delivery record.
The [handoff proposal](../../../core/004-handoff/research/) distinguishes those decisions.

## Evidence

The [process experiment][record] ran 14 schedules on Node 24 and 26. Seed 0 preserved `42B`
after a peer appended `B`. Replaying the append produced `42B42`. Seed 3 lacked a receipt.
Seed 9 repeated visible output after restore from a stale checkpoint.

Build the SDK and run `node tests/sdk/crash.ts`. The [driver](../../../../tests/sdk/crash.ts)
cuts real child processes at selected boundaries. The SDK restores the pending call without
dispatching it. The host supplies the journal. This experiment covers neither arbitrary
destinations nor a crash of the underlying storage system.

### Sorting receipts by call ID can replay the wrong branch

Suppose a cell races calls 1 and 2. Call 2 finishes first and the host records both replies
before a crash. Sorting by ID on restore delivers 1 first. The host ran neither tool twice,
yet the cell can choose a different next tool.

The predecessor host encountered this case with `Promise.race`. It replayed recorded results
in commit order before reporting interrupted calls. It also had to preserve unread output:
the cell could no longer reproduce text that it had already emitted to a lost observer.
These are host responsibilities (`c4c08d96`, `DECISIONS.md`, lines 449–469).

[record]: https://github.com/wevm/zembed/commit/a018b96ca21cd3e6deac95e9c45c6c1e04dba56f
