# Reply order can change the next file edit after recovery

Two drivers restore the same script with the same three replies. One delivers the remaining
replies in their recorded order. The other sorts them by call ID. A script that edits the
file named by the first reply can now choose a different file.

The proposed handoff records two kinds of progress: which effects committed and which results
the script has consumed. A replacement driver needs both to reproduce the next action.

In the probe, sorting replies can change the edit even after C wins.

```text
Journal (call ID : reply)      [3:C]  [2:B]  [1:A]
                                 |      ^
                             consumed   cursor at transfer

Resume policy      Deliver next     Proposed edit (winner/order/input)
----------------   --------------   ----------------------------------
Keep journal       B then A         C/CBA/ABC
Sort by call ID    A then B         C/CAB/ABC
                                      ^^^
                                      Only delivery order changes.
```

## Keep the private result and its receipt together

Consider a command that replaces a file and returns its digest. If the driver dies after
the file changes, the caller needs to learn whether the command finished. Rerunning it
can consume different input. Reading the file cannot identify which job wrote it.

Stage the private changes under a separate root. Publish that root and the terminal receipt
in one [store decision](../../005-store/research/). A replacement driver can then answer by
job ID even if the original reply never arrived. This keeps the previous root live until
publication and requires space for both versions.

## A delivery cursor separates pending replies from consumed replies

Call IDs identify the recipients. A sequence records the order of delivery. A cursor marks
the next reply in that sequence. Saving the cursor with the continuation prevents a replacement
driver from delivering a result that the script already consumed.

The same issue appears inside a pipeline. A reader may consume a byte before the writer
learns that its write succeeded. The [driver](../../001-execution/research/) needs to preserve
the pending acknowledgment even when the pipe is empty.

## A missing external receipt can block recovery

An outside service may commit an append and lose the reply. A private rollback cannot undo
that append. A replacement owner needs a matching receipt or a way to reconcile the original
request. Otherwise it must report uncertainty and prevent a conflicting operation.

This trades availability for safety. A provider that can reject stale requests and retain
outcomes can shorten the pause. A shorter lease alone cannot. The design assumes the store
survives driver loss and does not cover rollback of the store itself.

## Evidence

- [Process cuts](evidence/crash-cuts.md) exposed a zero-filled replacement in agentOS 0.4.9 despite a healthy SQLite database. A single publication avoided mixed results in the Zembed probe.
- Preserving [delivery order](evidence/delivery-order.md) reproduced the next proposed edit in
  all 36 histories. Sorting pending replies changed 16 proposed edits and eight race winners.
- [Destination checks](../../005-store/research/evidence/provider-fencing.md) distinguish ownership of the machine from authority to finish a write elsewhere.
