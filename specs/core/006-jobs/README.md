# 006. Jobs

**A job runs cooperating programs under one driver and connects adjacent stages with bounded byte pipes.**

## Motivation

A writer can offer more bytes than a pipe can hold. A driver that waits inside the write
cannot run the reader. A driver that retries the entire offer can duplicate bytes.

## Design

The driver owns the job image. It selects a ready process, runs one program step and
records the action before it selects another process. A pipeline suspends its parent.
The first stage inherits input and the last inherits output.

```text
writer                         pipe                         reader
offer -> accepted prefix -> [head, ... unread bytes] -> delivered prefix
         remaining suffix       len <= capacity
```

Each pipe owns a 4,096-byte ring. The job fixes its capacity at admission, from 1 to
4,096 bytes inclusive. The ring retains indices, bytes and two closure flags, not pointers
into a program. The driver serializes operations.

An empty request returns zero. A nonempty write accepts as many bytes as fit. The writer
advances by the returned count, not by the offer length. A full pipe returns `WouldBlock`.
The driver retains a pending prefix up to the pipe capacity and retries it before resumption.

A nonempty read takes the oldest available bytes up to the request size. An empty pipe
returns `WouldBlock` while the writer remains open. Neither refusal changes the queue.

Each endpoint closes once. Repeated closes have no effect. Writer closure allows the
reader to drain the queue before EOF. Reader closure ends reads immediately. Either close
causes nonempty writes to return `BrokenPipe` even if the queue has no space.

The driver keeps up to 16 wake times outside the portable image. A sleeping stage costs no
fuel while a sibling runs. When no process can run, the driver waits for the earliest wake.
Two siblings that sleep for 1 ms and 3 ms consume 3 ms of timer budget together.

The [process simulation](../../../tests/sim/utility_process.zig) checks this schedule at both
wakes. It also checks that portable jobs refuse a timer, and that a callback cannot replace
the `echo` child of `xargs`. The pipe model below does not model time.

## Laws and invariants

P names a single pipe transition. These safety laws assume one driver and a fixed capacity.
They do not guarantee that a program yields or that a peer eventually reads.

- **P1. An open pipe accepts the longest prefix that fits or waits when full.** Inv `Prefix`. Mutation `spec:full`, `code:full`. Test `sim:jobs`.
- **P2. A read partitions the queue into the delivered prefix and the remaining suffix.** Inv `Fifo`. Mutation `spec:corrupt`, `code:corrupt`. Test `sim:jobs`.
- **P3. An open reader drains bytes before EOF and waits on an empty live pipe.** Inv `Drain`. Mutation `spec:early`, `code:early`. Test `sim:jobs`.
- **P4. A closed endpoint breaks nonempty writes without consuming space.** Inv `Broken`. Mutation `spec:ignore`, `code:ignore`. Test `sim:jobs`.

## Alternatives

A contiguous queue can shift every unread byte on each read. The ring copies only the
transferred bytes, in at most two spans. It costs one head index per pipe. Waiting for
a whole offer would prevent an oversized write from ever making progress.

## Verification

For capacity `c`, byte `i` occupies `(head + i) % c` for `0 <= i < len`. Initially
`len = 0`. An append uses the next `n <= c - len` slots. Their offsets differ from
every live offset by less than `c`, so none aliases a live byte.

A read advances `head` by `n <= len` modulo `c`. New offset `i` therefore denotes old
offset `i + n`. Closure and refusal leave the indices and contents intact. These steps
preserve the representation across any sequence of operations.

The [model](tla/Jobpipes.tla) represents a queue as a sequence. TLC checks capacities 1
and 3 with byte values 0 and 255 and requests of zero through two bytes. Witnesses require
a partial write and a drain after writer closure.

The [lab](../../../tests/labs/jobpipes_lab.zig) replays every edge from reset and 1,000
seeded walks of 60 steps per capacity. It compares queue contents, endpoint flags, counts,
return codes and read buffers. This does not cover all capacities or driver schedules.

The [driver simulation](dst/main.zig) crosses five capacities with four read sizes.
It also blocks the reader on a file request, then releases it, closes it or cancels the job.
Both checks must catch all four [code mutations](tla/mutations.json).

```sh
# Check the bounded model, lab and driver against the planted bugs.
zig build spec lab mutate -Dpackets=jobpipes -Dtla2tools="$TLA2TOOLS_JAR"
zig build test-jobs
zig build mutants trace -Dpackets=jobpipes
```

## References

- [Driver](../../../src/kernel/root.zig) and [pipe](../../../src/kernel/pipe.zig).
- [Kernel pipes and output](../001-kernel/README.md#pipes-and-output).
- [Job handoff](../004-handoff/README.md).

### Research

- [A full pipe must leave its reader runnable](research/README.md).

### Prior art

- [POSIX read](https://pubs.opengroup.org/onlinepubs/9799919799/functions/read.html) distinguishes an empty pipe with writers from EOF.
- [POSIX write](https://pubs.opengroup.org/onlinepubs/9799919799/functions/write.html) defines broken pipes. Jobs permit partial writes even for small offers to support one-byte queues.
