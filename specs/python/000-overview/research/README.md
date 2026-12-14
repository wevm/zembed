# Python checkpoints between a file read and its return

A file read can finish before the Python caller receives its bytes. If the host stops in
that interval, the caller's frame identifies where to return but cannot supply the result.
Repeating the read after a peer edits the file changes what the caller observes.

The proposed transfer test distinguishes an old result from a fresh read.

```text
Host 1      read file --> record AB for call R --> stop before return
                                 |                         |
Peer                             |             append C: AB -> ABC
                                 v                         |
Host 2                  resume Python                      v
                                 |                     live file
                                 |                         |
                     Return from R       Fresh read        |
Use saved result          AB                 ABC <---------+
Reopen for both           ABC (wrong)        ABC <---------+
```

The proposed interpreter would save the reason for suspension, progress within the builtin
and the next Python instruction. The machine's effect ID would connect the suspended call
to its [recorded result](../../../core/004-handoff/research/). An extension that hides this
state would prevent handoff until it returns.

A host Python process offers access to installed libraries but ties those calls to the host.
Keep language, library and native extension coverage separate. Support for portable waits
alone does not establish CPython compatibility.

## Evidence

### Generator and interpreter suspension capture different state

RustPython's [frame resume][frame] supplies a value to a suspended generator or coroutine.
A trampoline can run nested Python calls without a Rust frame per call. This mechanism alone
does not serialize an arbitrary native operation at a process boundary.

Monty pairs a [reason for suspension][reason] with [saved interpreter state][state]. This
pattern lets a host distinguish a pending operation from a suspended Python call.

The [combined Wasm experiment](../../../core/000-overview/research/#evidence) tested shared
bytes and load size only. It did not checkpoint Python.

### Proposed transfer test: an old result and a fresh read must differ

Suspend after a file operation returns `AB` but before Python consumes it. Append `C` from
a peer. Resume on the other target. The saved result must remain `AB` and a fresh read must
return `ABC`. Reopening the path for both reads would return `ABC` twice.

Run the reverse direction and cut before the result commits. Do not infer completion from
the current file.

[frame]: https://github.com/RustPython/RustPython/blob/b2626c56dedfbd7d6f516e53f2fc392a514a0b31/crates/vm/src/frame.rs#L2527-L2558
[reason]: https://github.com/pydantic/monty/blob/c0204f9134d40db27d68cf91c537e2864ede50ec/crates/monty/src/run_progress.rs#L33-L51
[state]: https://github.com/pydantic/monty/blob/c0204f9134d40db27d68cf91c537e2864ede50ec/crates/monty/src/run_progress.rs#L824-L866
