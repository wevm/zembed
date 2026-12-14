# PY-000. Python interpreter

**Zembed's proposed Python interpreter will own its execution state and resume at the precise operation that stopped.**

## Motivation

A Python call can spend its allowance in a native primitive or wait for a remote file.
Counting bytecode alone cannot bound that work. Fetching the file and restarting the script
could repeat an earlier effect.

## Design

`python()` registers the interpreter. `os.py.exec`, `python3` and `python` select the same program.
Build the parser, compiler, virtual machine and builtins from scratch in Zig. Native and Wasm
hosts run the same interpreter. Neither target needs a host Python installation.

```text
State at a suspended call:
frame     code ID | instruction offset | locals | operand stack | exception state
heap      objects | shared references | module namespaces
builtin   operation | partial result | next input or output position
kernel    request ID | saved result or wait | remaining budget
```

Resolve local names across each code block before execution. Keep frames and object references
in portable storage. A suspended builtin retains its progress explicitly. For example, a
reduction keeps its accumulator and iterator position instead of restarting the iteration.

Charge work inside long operations and reserve space before allocation. Route imports and
file access through the machine. List supported syntax, builtins and modules. Reject unsupported
syntax before execution. Missing modules never trigger a host import or native extension load.

### Compatibility levels

Publish support separately for each target and image. An interpreter can run a script without
supporting every library it might import. A shell inspection can identify `python3` but cannot
predict every import. A missing dependency after dispatch never selects another interpreter.

| Level | Required behavior |
| --- | --- |
| Language and commands | Document syntax and builtins. Match [invocation][args] via `-c`, `-m`, stdin and files, including `sys.argv`, exit status and exceptions. |
| Standard library | List supported modules and operations. Resolve imports and file calls on the [live volume](../../core/002-volume/README.md#live-workspaces). Use kernel jobs for any supported subprocess calls. |
| Optional packages | Load versioned code and data separately. Advertise only the tested operations for each package. Bind saved work to matching images. |

Preserve the caller's directory, environment, streams, limits and cancellation. Treat explicit
`/usr/bin/python` and `/usr/bin/python3` [aliases][aliases] as virtual names only when registered.
Never search the host. Report unsupported nesting, streaming or handoff before starting that mode.

## Laws and invariants

- **Accounting.** Charge work inside the interpreter, including native primitives, against the same job. A host deadline cannot substitute for a fuel meter.
- **Files.** Resolve paths through the caller's view. Resume a deferred operation at the original call or refuse the mode before admission.
- **Recovery.** Reject durable work unless the adapter can restore its frames and pending operations. Never restart source to reconstruct a stack.

## Alternatives

A host process can expose a different set of modules and files. An existing VM can suspend a
thread without exposing the state of each builtin. Owning the interpreter lets the machine
checkpoint that state without a native stack or a second runtime.

## Verification

Use a pinned CPython release only as a test oracle. Compare output, exception types and file
changes for supported programs. The kernel model alone does not check Python semantics.

- **Name binding.** Read a local before its assignment with a global of the same name. Expect `UnboundLocalError`.
- **Continuation.** Pause a reduction after two unequal inputs. Restore on the other target and compare its result and fuel with uninterrupted execution.
- **Shared files.** Change `19` to `21` with `os.fs.edit`. Python must read the new value and emit `42` when it doubles the number.
- **Delayed import.** Append a marker before importing a module from a cold mount. Resume inside the import. Require one marker and one module initialization.
- **Commands.** Run both aliases directly and from a pipeline. Compare `argv`, binary stdin, both output streams and `sys.exit(7)`. Cancel a blocked child.

For [Nanocode adoption](../../core/000-overview/README.md#nanocode-adoption-gates), compare with
its [embedded RustPython][embedded] separately from its [downloadable CLI helper][cli].
Keep the existing interpreter for workloads outside the verified subset. Neither comparison
implies support for arbitrary CPython wheels or native extensions.

Before retiring that interpreter, inventory the required [packages][packages] and their data.
For example, require `numpy.dot([2, 5], [6, 6])` to return `42`, a pandas grouping to match
the reference rows and a Matplotlib plot to render with the expected dimensions and data.
An import alone cannot establish package compatibility.

## References

[Program admission](../../core/001-kernel/README.md#program-admission) and [checkpoints](../../core/004-handoff/README.md#automatic-checkpoints)

[args]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/lib.rs#L303-L397
[aliases]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/shell.rs#L99-L165
[embedded]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/lib.rs#L438-L472
[cli]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/bin/nanocode/src/python.rs#L21-L79
[packages]: https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python-data/build.rs#L15-L22

### Prior art

- [Python's execution model](https://docs.python.org/3/reference/executionmodel.html#resolution-of-names) defines local scope across the entire block, including references before an assignment.
- [Nanocode's limiter](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/patches/rustpython-vm/src/vm/limit.rs#L1-L29) identifies native work between polls. Each adapter needs a bound on that interval.
- [Its shell adapter](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/shell.rs#L168-L260) can rerun code against a larger file copy. That strategy cannot preserve an exact continuation.

[Specs](../../README.md)
