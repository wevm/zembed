# Session bindings and suspended calls in JavaScript checkpoints

A closure captures an object in one script. A second script changes the object through an
alias. Copying the two bindings independently can leave the closure reading the old value.
Replaying the first script to rebuild the alias can repeat a tool call.

The checkpoint keeps two paths to one object while the second script waits.

```text
Turn 1   const box = {n: 1}, read = () => box.n
         Turn drains. The session keeps both bindings.

Turn 2   const alias = box              new run, fresh budget
         alias.n = await tools.next()   waiting for the host

         snapshot ----------------> thaw, same remaining budget

         read() --> box ----+
                            +--> {n: 1} -- host replies 9 --> {n: 9}
                    alias --+

         read() returns 9 because both paths reach the same object.

If each binding held a separate copy:
         read() --> box -------> {n: 1}   read() returns 1
                    alias -----> {n: 9}   only this copy changes
```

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

### Removing the wrapper alone lost information

The first Nanocode pilot removed the proxy and cut tool CPU from 28.46 to 12.17 ms.
It also sent `null` where the adapter previously supplied `{}` for a missing argument.
Replacing every `null` with `{}` would corrupt an explicit `null` instead.

The adapter needs one additional bit only when an input is absent. Saving that bit with
the pending call lets a replacement host recover the distinction. A useful control groups
both forms under the same tool name and restores the batch before inspecting its inputs.
The [old prelude failed][args] both the Rust restore and TypeScript mixed-input checks.

The pilot and the 30-round comparison used separate controls. The pilot demonstrates why
timing a wrapper deletion before checking the transcript would favor an incompatible change.

[session]: https://github.com/wevm/zembed/commit/7886009db29a82e5fad72c77b1e00498804e34a4
[reports]: https://github.com/wevm/zembed/commit/b916056d643d3b063fb5b2304ade430d502eb6bc
[args]: https://github.com/wevm/zembed/commit/1659324d5669c006aef549b1f991039076f70946
