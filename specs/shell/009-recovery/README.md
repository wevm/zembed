# SH-009. Recovery boundary

**A shell call returns a terminal result or an error, never a portable continuation.**

## Motivation

A missing result does not establish that a script made no changes. Repeating a call
can duplicate file effects.

## Design

```text
preflight -> rejection                         no script effects
          -> dispatch -> file changes -> error  earlier changes can remain
                      -> normal exit           byte streams and status
```

The request owns variables, expanded arguments and output buffers. A pipeline also
depends on driver state outside the kernel image, including utility results and pending
file requests. The driver releases the job on return. No SDK shell operation restores it.

## Laws and invariants

- **Result.** A nonzero guest exit still returns stdout, stderr and status. An SDK
  error after dispatch does not roll back earlier volume operations.
- **Retry.** Another `exec` starts a new script. A live owner shares its private files
  across calls, not shell variables or a delivery record.
- **Loss.** A caller cannot infer a safe replay point from source and inspection alone.
  The shell offers no crash recovery guarantee for that volume.

## Alternatives

A kernel snapshot alone omits the driver's borrowed slices. Replaying source reconstructs
control flow only by issuing effects again.

## Verification

The [SDK probe](../../../tools/shell_probe.zig) prints `AA` after two appends. This
illustrates why replay can duplicate data. It does not simulate a crash.

```sh
# Repeat an append against the same private file.
zig build shell-probe
./zig-out/bin/shell-probe -c 'printf A >> log; printf A >> log; cat log'
```

## References

[Call lifetime](../../../src/shell/root.zig), [driver state](../../../src/shell/pipeline.zig),
[admission](../002-admission/README.md).

### Prior art

[POSIX.1-2024 §2.7.3][p]
defines append at the end of the file, which makes repeated writes observable.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_07_03

[Specs](../../README.md)
