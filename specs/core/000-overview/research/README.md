# Share the workspace, load interpreters separately

**Programs should share a machine without sharing an interpreter.** An agent can start a
script, change a file from another program, then resume the script on a different host.
The file must reflect the change. The suspended computation must still belong to the script.

## Draw the boundary at shared decisions

Giving each interpreter a private workspace looks simple until two programs hold it open.
Copying files on entry and exit cannot preserve the order of concurrent edits. A single
monolithic runtime solves that problem at the cost of loading every language together.

Instead, the [kernel](../../001-kernel/research/) decides who may run and which wait a reply
settles. The [volume](../../002-volume/research/) decides which file version an operation
observes. Each interpreter owns its frames and its language semantics. The host supplies I/O.

That division also sets the [recovery boundary](../../004-handoff/research/). Restoring a
JavaScript frame must not roll back a live workspace. Persisting a workspace cannot resume
the script. The machine needs both records and a decision about which ones belong together.

## Pay for the programs a host installs

Separate images reduce the default download and make interpreter versions explicit. They
also introduce a boundary on every shared operation. Keep large buffers near the data and
send bounded requests across that boundary. Compare [file access strategies](../../003-files/research/).

The SDK runs JavaScript. The proposed [shell](../../../shell/000-overview/research/) and
[Python](../../../python/000-overview/research/) need their own suspension models. Reconsider
a combined image if frequent crossings cost more than optional loading saves on both targets.

## Evidence

### A suspended program must observe a peer's commit

Start a JavaScript cell on a file containing `A`. Suspend it at a tool call. Let one shell
append `B` while another append waits, then finish the pending `C` and append `P` from Python.
Resume JavaScript from its snapshot and compare with a fresh open.

In a Wasm experiment under Node, both reads returned `ABCP`. The module imported no host
filesystem or process operations. Restoring a private copy per interpreter would let the
JavaScript cell return `A`. The volume must also bind each read to its source revision.

This experiment used existing interpreters for comparison. Only JavaScript crossed the
snapshot boundary. It did not demonstrate shell or Python recovery, or a complete Zembed OS.

### The image dominates the cost of adding Python

These are whole Wasm modules after `wasm-opt -Oz`, before transport compression. Build the
same memory volume with the indicated drivers and compare file lengths and import tables.
The historical JavaScript control used [db4d4e0][base].

| Linked experiment | Bytes |
| --- | ---: |
| Standalone Zembed cell | 777,238 |
| Zembed cell with Node APIs | 1,040,327 |
| Memory volume alone | 215,783 |
| Volume, psh and utilities without Git | 5,083,198 |
| Volume, shell and Zembed through Rust | 6,306,312 |
| Same combination with RustPython | 58,926,035 |

The Python data section held 20,161,270 bytes. The small script requested 42,965 bytes from
it. This suggests a separate library image. The builds differ in linking and data, so row
differences cannot predict the size of a Zig interpreter.

[base]: https://github.com/wevm/zembed/commit/db4d4e0e178db77e0958185eec975274787f7b3d
