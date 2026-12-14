# Session bindings and suspended calls in JavaScript checkpoints

A closure captures an object in one script. A second script changes the object through an
alias. Copying the two bindings independently can leave the closure reading the old value.
Replaying the first script to rebuild the alias can repeat a tool call.

A session keeps one realm, so both scripts refer to the same object. Each script starts
a new run with its own fuel budget. A fresh cell isolates unrelated scripts.

Resuming a suspended run also restores its next instruction, remaining fuel and outstanding
calls. The host still owns the journal. A snapshot alone cannot establish which external
effects ran or their [delivery order](../../../core/004-handoff/research/).

## Evidence

### A closure must still refer to the same object

The [session experiment][session] transferred four scenarios across all nine ordered pairs
of Zig, Rust and TypeScript. In the [shared transcript](../../../../tests/sdk/parity.ts),
a closure changes a box to 4. After transfer the script prints `[4,6,true,true]`.
This checks alias identity, the captured counter and the difference between a lexical binding
and a global property. Copying values alone loses part of that result.

### The transcript exposes lost and repeated calls

The second transcript places text between two calls, writes a key and yields. Restoring
reports the pending IDs without emitting the original calls again. Resolving the second
call first still produces `[42,"denied",3]`. Compare the whole transcript, not only the end.

The [Rust adapter experiment][reports] reused storage under matching limits and took a direct
path for a single effect. Mixed reports still need ordering. Dropping metadata or ignoring
changed limits failed the reuse checks.

A separate [argument experiment][args] kept omitted input distinct from explicit `null`
through restore. With a fixed adapter workload over 30 rounds, tool CPU fell from 28.62 to
12.01 ms after removing a guest proxy. This does not predict the latency of a remote tool.

[session]: https://github.com/wevm/zembed/commit/7886009db29a82e5fad72c77b1e00498804e34a4
[reports]: https://github.com/wevm/zembed/commit/b916056d643d3b063fb5b2304ade430d502eb6bc
[args]: https://github.com/wevm/zembed/commit/1659324d5669c006aef549b1f991039076f70946
