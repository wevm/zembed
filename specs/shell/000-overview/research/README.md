# One host thread can drive a shell pipeline

**Separate shell syntax, utility behavior and scheduling.** A parser can recognize a pipeline
without supplying either endpoint. Executing the host's Bash would also import its filesystem,
utilities and process lifecycle unless the host provides another isolation boundary.

For the proposed shell, run each stage until it needs input, output space or another host
result. Give the next ready stage a turn. A bounded pipe keeps a large producer from consuming
the entire workspace and lets a reader exit before the producer finishes.

The cost is explicit progress for every command that can wait. Preserve the stage, descriptor
identity, pending operation and accepted byte count across handoff. A native process can
instead keep its own stack when the host accepts that it cannot move the job.

## Evidence

### A live scheduler can wake the other endpoint

In psh, the [host trait][host] makes files, process waits and other effects pollable.
Its [scheduler][sched] puts woken task IDs on a queue. One embedding thread can advance a
reader while the writer waits for space. The host still decides which commands exist.

This supplies a scheduling pattern for Zig. A Rust future and its waker are live objects.
They do not supply a portable record of progress.

### A one-byte pipe exposes lost progress

Offer `AB`, let the consumer drain `A`, then transfer before the producer receives its count.
Require exactly `AB`. Running the producer to completion first can deadlock. Buffering all
output hides the deadlock and makes memory grow with the stream.

Repeat with an early reader exit and with a redirection that replaces the pipe endpoint.
Compare supported syntax with the [POSIX order][order] and utility output with each named
implementation. A passing [pipe model](../../../core/001-kernel/research/evidence/short-writes.md)
does not establish Bash or GNU utility compatibility.

[host]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/host.rs#L1-L16
[sched]: https://github.com/earendil-works/psh/blob/234d9a999dd82bed91046b018feedb2a2016a123/crates/psh-engine/src/sched.rs#L1-L7
[order]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_09_02
