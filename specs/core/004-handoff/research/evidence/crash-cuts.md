# A healthy database can hold half a file operation

**Check file bytes and job results after a fresh open.** SQLite can commit each individual
update correctly while the machine publishes an intermediate state. Killing a process at
the acknowledgment boundary also makes a complete write look like a failure.

```text
agentOS: replace "old" with 262,147 nonzero bytes

  "old" ---- commit length ----> zeros ---- commit map ----> replacement
    ^                              ^                             ^
    | abort first update           | abort second update         | neither
    0 SIGKILL cuts                 1 SIGKILL cut                 5 cuts

head.ts: kill at each * and reopen

  partial* --> staged* --> BEGIN --> root* --> receipt* --> COMMIT*
         |           |                   |            |           |
         +-----------+-------------------+------------+           |
         v                                                        v
  root 1, no receipt                                       root 2, code 7
```

## Separate persistence from execution recovery

The experiment used the Linux x86-64 [agentOS 0.4.9 sidecar][release], its matching embedded
package and Node 26.13.1. Wait for a guest marker and retained output, kill the sidecar with
`SIGKILL`, then open a new VM on the same SQLite database.

With the default root, the marker file disappeared. With `chunked_sqlite`, the marker and a
262,147-byte file survived. Neither VM listed the old process or returned its retained output.
A durable filesystem alone cannot recover a running job.

## Cut between size and content

Replace `old` with 262,147 nonzero bytes. The [chunked engine][engine] changes the length
before it saves the new block map. The [backend][backend] advances the metadata head twice.
First run without a fault, then abort each update separately with a SQLite trigger.

| Trigger | Committed advances | Fresh read |
| --- | ---: | --- |
| Abort first update | 0 | `old` |
| Abort second update | 1 | 262,147 zero bytes |
| No trigger | 2 | Exact replacement |

Repeat without triggers. Watch the committed generation from a read-only connection and kill
the writer. Classify by the actual generation after death. The writer can outrun the observer.

One of six targeted cuts stopped between updates. Five reached the second update, four of
those without a reply. `integrity_check` passed even for the zero-filled file. These cuts
demonstrate reachability, not a failure probability or a result for later releases.

## Publish one decision

The [head probe](../../dst/head.ts) stages objects before selecting the file root and terminal
receipt together. Five process cuts preserve one complete pair. Separate commits expose a
mixed pair after the root update and before the receipt commits.

This covers process loss with a surviving database. Power loss requires the store to establish
its own durable write ordering. External effects need [destination evidence](../../../005-store/research/evidence/provider-fencing.md).

[release]: https://github.com/rivet-dev/agentos/releases/tag/v0.4.9
[engine]: https://github.com/rivet-dev/agentos/blob/d980ae955be7dcacd77562cdfa6c4bcbe5285930/crates/vfs/src/engine/engines/chunked.rs#L147-L181
[backend]: https://github.com/rivet-dev/agentos/blob/d980ae955be7dcacd77562cdfa6c4bcbe5285930/crates/native-sidecar/src/plugins/chunked_sqlite.rs#L701-L723
