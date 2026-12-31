# PY-000. Python interpreter

**Zembed's proposed Python interpreter will own its execution state and resume at the precise operation that stopped.**

## Motivation

A Python call can spend its allowance in a native primitive or wait for a remote file.
Counting bytecode alone cannot bound that work. Fetching the file and restarting the script
could repeat an earlier effect.

## Design

`python()` registers the interpreter. `runtime.py.exec`, `python3` and `python` select the same tool.
Build the parser, compiler, virtual machine and builtins from scratch in Blood. Native and Wasm
hosts run the same interpreter. Neither target needs a host Python installation.

```text
State at a suspended call:
frame     code ID | instruction offset | locals | operand stack | exception state
heap      objects | shared references | module namespaces
builtin   operation | partial result | next input or output position
host      request ID | saved result or wait | remaining budget
```

Resolve local names across each code block before execution. Keep frames and object references
in portable storage. A suspended builtin retains its progress explicitly. For example, a
reduction keeps its accumulator and iterator position instead of restarting the iteration.

Charge work inside long operations and reserve space before allocation. Route imports and
file access through the caller's view. List supported syntax, builtins and modules. Reject unsupported
syntax before execution. Missing modules never trigger a host import or native extension load.

### Tools and requests

The global `tools` calls the custom tools the view grants, as `tools.market.price("ACME")`. A
call takes at most one argument, which `json` encodes, and returns the decoded result. A failure
raises `RuntimeError` with the tool's message. `urllib.request` sends HTTPS GET requests through
the network tool and raises `URLError` for a refusal.

A call that waits stops at its bytecode instruction, which runs again with the reply. Frames,
threads and generators stay in place. A call inside a `subprocess` child raises `RuntimeError`,
since the child runs within one instruction of its parent. Files, commands and interpreters are
no `tools` in Python: use `open` and `subprocess`.

### Compatibility levels

Publish support separately for each target and image. An interpreter can run a script without
supporting every library it might import. A shell inspection can identify `python3` but cannot
predict every import. A missing dependency after dispatch never selects another interpreter.

| Level | Required behavior |
| --- | --- |
| Language and commands | Document syntax and builtins. Support `-c`, `-m`, stdin and files. Preserve `sys.argv`, exit status and exceptions for each invocation. |
| Standard library | List supported modules and operations. Resolve imports and file calls on the [live volume](../../core/002-volume/README.md#live-workspaces). Restrict subprocess calls to permitted programs. |
| Optional packages | Load versioned code and data separately. Advertise only the tested operations for each package. Bind saved work to matching images. |

Preserve the caller's directory, environment, streams, limits and cancellation. Accept
`/usr/bin/python` and `/usr/bin/python3` only when the host registers those exact virtual names.
Never search the host. Report unsupported nesting, streaming or handoff before starting that mode.

## Laws and invariants

- **Accounting.** Charge work inside the interpreter, including native primitives, against the same budget. A host deadline cannot substitute for a fuel meter.
- **Files.** Resolve paths through the caller's view. Resume a deferred operation at the original call or refuse the mode before admission.
- **Recovery.** Reject durable work unless the adapter can restore its frames and pending operations. Never restart source to reconstruct a stack.

## Alternatives

A host process can expose a different set of modules and files. An existing VM can suspend a
thread without exposing the state of each builtin. Owning the interpreter lets the machine
checkpoint that state without a native stack or a second interpreter.

## Verification

Use a pinned CPython release only as a test oracle. Compare output, exception types and file
changes for supported programs. The execution model alone does not check Python semantics.

- **Name binding.** Read a local before its assignment with a global of the same name. Expect `UnboundLocalError`.
- **Continuation.** Pause a reduction after two unequal inputs. Restore on the other target and compare its result and fuel with uninterrupted execution.
- **Shared files.** Change `19` to `21` with `runtime.fs.edit`. Python must read the new value and emit `42` when it doubles the number.
- **Delayed import.** Append a marker before importing a module from a cold mount. Resume inside the import. Require one marker and one module initialization.
- **Commands.** Run both aliases directly and from a pipeline. Compare `argv`, binary stdin, both output streams and `sys.exit(7)`. Cancel a blocked child.

Run each [required workload](../../core/004-handoff/README.md#recovery-across-programs)
inside the embedded interpreter on both targets. A host executable cannot satisfy this check.
Report unsupported workloads separately. Do not infer support for arbitrary wheels or native extensions.

Test optional packages with their versioned data, including fonts and time zone rules.
Require `numpy.dot([2, 5], [6, 6])` to return `42`. Compare a pandas grouping with the
reference rows and check a Matplotlib plot's dimensions and data. An import alone cannot
establish package compatibility.

## References

[Tool admission](../../core/001-execution/README.md#tool-admission) and [checkpoints](../../core/004-handoff/README.md#automatic-checkpoints)

### Prior art

- [Python's execution model](https://docs.python.org/3/reference/executionmodel.html#resolution-of-names) defines local scope across the entire block, including references before an assignment.
- [Python's command line](https://docs.python.org/3/using/cmdline.html#interface-options) defines how each invocation selects the program and `sys.argv[0]`.

### Research

[Python checkpoints between a file read and its return](research/README.md)

[Specs](../../README.md)
