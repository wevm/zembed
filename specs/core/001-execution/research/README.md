# Late replies after cancellation and slot reuse

Suppose a call stops waiting for an append and another call reuses its slot. A late reply
can confirm the append. Delivering it to the new occupant would wake the wrong caller.
Discarding it could leave a replacement host unable to determine what happened.

The proposed recovery protocol asks two questions about the same late reply.

```text
Slot 4      call A waits      cancel A       call B waits
            ticket T1 --------> retired       ticket T2
                 |                                |
                 +-- append E --> late reply      |
                                      |           |
Can it wake B?                        +--> T1 != T2 --> B still waits
                                      |
Did the append commit?                +--> receipt for E --> confirmed

Wrong shortcut: match slot 4 alone --> B resumes with A's result
```

## A continuation records where to resume

A native thread preserves a call stack cheaply while its process lives. A browser cannot
offer that thread to a replacement process. Replaying a script instead risks repeating the
last tool call. Both approaches leave progress implicit in the original host.

The proposal represents each runnable program by a continuation. A step consumes an event and
selects work. The driver runs that work and returns a completion. The interpreter can keep
its internal representation as long as it can export a stopped state at a supported boundary.

## Cancellation, takeover and completion retire different identities

A ticket identifies the waiter until cancellation. An ownership epoch authorizes publication
until takeover. The effect ID survives both events, so the new owner can match a late receipt
to the append without resuming either call.

This costs more bookkeeping than a stack of callbacks. Keep purely local computation inside
the interpreter. Cross the host boundary for scheduling, shared resources or effects that
can outlive a call. A host-only operation without portable state must constrain handoff.

## Evidence

- [Wait identity](evidence/wait-identity.md) compares native scheduling, slot reuse, reply identity and restart behavior.
- [Short writes](evidence/short-writes.md) show which progress a checkpoint loses if it saves the pipe contents alone.
- [Handoff research](../../004-handoff/research/) follows the same distinction across driver loss and publication.
