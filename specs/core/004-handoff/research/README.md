# Recovery must preserve the next action

**A replacement driver should make the same next decision as an uninterrupted one.** A
filesystem backup can restore every file and still lose a job. A snapshot can restore every
instruction and still repeat an external write.

## Keep the private result and its receipt together

Consider a command that replaces a file and returns its digest. If the driver dies after
the file changes, the caller needs to learn whether the command finished. Rerunning it
can consume different input. Reading the file cannot identify which job wrote it.

Stage the private changes under a separate root. Publish that root and the terminal receipt
in one [store decision](../../005-store/research/). A replacement driver can then answer by
job ID even if the original reply never arrived. This keeps the previous root live until
publication and requires space for both versions.

## Save what the program has observed

Two calls can complete in either order. A script might edit the file named by the first reply.
Saving the replies by ID preserves their contents but loses the winner. Save the order and
how far delivery progressed alongside the continuation.

The same issue appears inside a pipeline. A reader may consume a byte before the writer
learns that its write succeeded. The [kernel](../../001-kernel/research/) needs to preserve
the pending acknowledgment even when the pipe is empty.

## Stop where the machine has no answer

An outside service may commit an append and lose the reply. A private rollback cannot undo
that append. A replacement owner needs a matching receipt or a way to reconcile the original
request. Otherwise it must report uncertainty and prevent a conflicting operation.

This trades availability for safety. A provider that can reject stale requests and retain
outcomes can shorten the pause. A shorter lease alone cannot. The design assumes the store
survives driver loss and does not cover rollback of the store itself.

## Evidence

- [Process cuts](evidence/crash-cuts.md) exposed a zero-filled replacement in agentOS 0.4.9 despite a healthy SQLite database. A single publication avoided mixed results in the Zembed probe.
- [Delivery order](evidence/delivery-order.md) changed the next edit in 16 of 36 transfer histories when the replacement driver sorted replies.
- [Destination checks](../../005-store/research/evidence/provider-fencing.md) distinguish ownership of the machine from authority to finish a write elsewhere.
