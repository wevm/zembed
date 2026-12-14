# Partial writes across shell pipeline checkpoints

A pipe can be empty for two reasons. The writer may still be waiting to send its first byte,
or the reader may have consumed that byte before the writer received an acknowledgment.
Restoring the same writer position in both cases loses or duplicates a byte.

In the pipe model, the writer still needs the count after the pipe drains.

```text
Writer                  Pipe (capacity 1)       Reader output
offer AB -------------> [A]                     empty
wait for count          [ ] ------------------> A
---------------- checkpoint before acknowledgment ----------------

Resume rule             Next offer              Final output
Infer zero from [ ]     AB -------------------> AAB  (duplicate A)
Assume both fit         none -----------------> A    (missing B)
Deliver count 1         B --------------------> AB   (exact)
```

The proposed shell would run each stage until it needs input, output space or a host result.
When the pipe fills, the same thread can run the reader. This keeps memory bounded even
when the producer can generate more data than the reader will consume.

Each checkpoint would pair the pipe contents with the stage, descriptor identity, pending
operation and accepted byte count. A native shell can keep progress on its own stack if
the job never needs to move to another host.

## Evidence

### A live scheduler can wake the other endpoint

In psh, the [host trait][host] makes files, process waits and other effects pollable.
Its [scheduler][sched] puts woken task IDs on a queue. One embedding thread can advance a
reader while the writer waits for space. The host still decides which commands exist.

This supplies a scheduling pattern for Zig. A Rust future and its waker are live objects.
They do not supply a portable record of progress.

### A one-byte pipe exposes lost progress

Offer `AB`, let the consumer drain `A`, then transfer before the producer receives its count.
Resending both bytes produces `AAB`. Assuming a full write leaves only `A`. Delivering the
saved count of one makes the producer send just `B`, so the reader receives `AB`.

Repeat with an early reader exit and with a redirection that replaces the pipe endpoint.
Compare supported syntax with the [POSIX order][order] and utility output with each named
implementation. A passing [pipe model](../../../core/001-execution/research/evidence/short-writes.md)
does not establish Bash or GNU utility compatibility.

[host]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/host.rs#L1-L16
[sched]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/sched.rs#L1-L7
[order]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_09_02
