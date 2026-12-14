# A portable kernel schedules work it can describe

**An agent should be able to leave a machine while a program waits and return on another
host.** The hard part is deciding what a wait means once the thread that issued it no
longer exists.

## Keep the decision in the kernel

A native thread preserves a call stack cheaply while its process lives. A browser cannot
offer that thread to a replacement process. Replaying a script instead risks repeating the
last tool call. Both approaches leave progress implicit in the original host.

Represent each runnable program by its continuation. A kernel step consumes an event and
selects work. The driver runs that work and returns a completion. The interpreter can keep
its internal representation as long as it can export a stopped state at a supported boundary.

## Separate a wait from the effect it caused

Suppose a job cancels an append and another job reuses its slot. The old reply must not
wake the new job. Yet it may still prove that the append reached the destination.

Use a short-lived ticket for the waiter, a durable identity for the external effect and
an ownership epoch for publication. Their lifetimes differ. Cancellation ends the wait,
takeover ends the old owner's authority and reconciliation settles the effect.

This costs more bookkeeping than a stack of callbacks. Keep purely local computation inside
the interpreter. Cross the kernel boundary for scheduling, shared resources or effects that
can outlive a call. A host-only operation without portable state must constrain handoff.

## Evidence

- [Embedded kernel designs](evidence/embedded-kernels.md) compare native scheduling, slot reuse, reply identity and restart behavior.
- [Short writes](evidence/short-writes.md) show which progress a checkpoint loses if it saves the pipe contents alone.
- [Handoff research](../../004-handoff/research/) follows the same distinction across driver loss and publication.
