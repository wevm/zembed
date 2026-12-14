# A full pipe must leave its reader runnable

A producer can offer more data than a pipe holds. A blocking write would stop the only
driver that could drain the pipe. A whole-stream buffer would grow with the producer’s output.

```text
Decision: transfer AB through a one-byte pipe

Blocking driver     accept A -> wait for room -> reader never runs

Cooperative driver  accept A -> park writer -> reader drains A
                            -> deliver count 1 -> offer B -> reader drains B
```

## Keep the count with the writer

After the reader drains `A`, the empty ring looks identical to a ring that accepted nothing.
The writer needs a separate count. Inferring progress from occupancy duplicates `A`.
Advancing by the offer length loses `B`.

The scheduler scans at most 16 slots from its last cursor. A ready queue would avoid the scan
but would also need duplicate wake suppression. Revisit that tradeoff if the slot limit grows.
Each ring owns one reader and one writer. Nested pipelines borrow their parent’s endpoints.

If a reader requests a live append, a peer can run until the driver returns the receipt.
Cancellation cannot undo a confirmed append. An outstanding write without a receipt makes the
result uncertain. A host must fence completions by job, epoch and slot generation.

## Evidence

The [workspace worker][worker] polls a shell with a work allowance. A yield schedules another
poll. A wait needs an outside wake. The kernel keeps that distinction with explicit continuations
and a bounded process table instead of per-command stacks.

The [upstream pipe][pipe] accepts a prefix and wakes the opposite endpoint. The [patched
writer][patched] may also yield with space available. The kernel instead rotates the cursor
after each poll. It never materializes a host descriptor.

[POSIX read][read] distinguishes a temporarily empty pipe from EOF. [POSIX write][write]
defines `EPIPE` when no reader remains. The kernel reports `broken` without host signals.
It permits short writes below `PIPE_BUF` because a pipe can hold one byte.

The [short-write study](../../001-kernel/research/evidence/short-writes.md) compares three
progress rules. The [benchmark](../../../../bench/jobs/README.md) measures one edge against
a Linux pipe and a direct copy. Neither control measures a full shell or a durable host.

[worker]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/runtime/workspace/src/worker.rs#L357-L416
[pipe]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/pipe.rs#L108-L200
[patched]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/patches/psh/crates/psh-engine/src/pipe.rs#L405-L437
[read]: https://pubs.opengroup.org/onlinepubs/9799919799/functions/read.html
[write]: https://pubs.opengroup.org/onlinepubs/9799919799/functions/write.html
