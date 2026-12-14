# PY-000. Python interpreter

**Zembed's proposed Python interpreter will own its execution state and resume at the precise operation that stopped.**

## Motivation

A Python call can spend its allowance in a native primitive or wait for a remote file.
Counting bytecode alone cannot bound that work. Fetching the file and restarting the script
could repeat an earlier effect.

## Design

`python()` registers the interpreter. `os.py.exec` and `python3` select the same program.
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

## References

[Program admission](../../core/001-kernel/README.md#program-admission) and [checkpoints](../../core/004-handoff/README.md#automatic-checkpoints)

### Prior art

- [Python's execution model](https://docs.python.org/3/reference/executionmodel.html#resolution-of-names) defines local scope across the entire block, including references before an assignment.
- [Nanocode's limiter](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/patches/rustpython-vm/src/vm/limit.rs#L1-L29) identifies native work between polls. Each adapter needs a bound on that interval.
- [Its shell adapter](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/core/python/src/shell.rs#L168-L260) can rerun code against a larger file copy. That strategy cannot preserve an exact continuation.

[Specs](../../README.md)
