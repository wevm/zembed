# SH-008. Host isolation

**A script can use only the view's embedded programs and explicit file grants.**

## Motivation

Installing a language must not grant access to the host's executables, environment,
working directory or open files.

## Design

```text
owner -> scoped view -> sh -> inspect -> names and reasons
                           -> exec    -> utility buffers
                                      -> fs grant -> private volume
                                                  -> mount grants -> /w worker
```

`sh()` installs the interpreter and its commands. A program allowlist must retain `sh`
and each utility it permits. With `python()`, retain `py` for both `python` and `python3`
in [shell lists](../004-registry/README.md). Retain `fs` separately for file operations.
The view supplies the private working directory and read and write grants.

For literal `/w` paths, admission also checks the [mount](../../core/008-mounts/)
guard and the view's mount rights. Read needs one right. Append and replace need
both since the worker returns file bytes. Neither `ls` nor the
[private file changes](../017-change/README.md#private-shell-commands) can use this mount.

Shell Python shares the list's claim for `/w` paths only. Admission checks a literal
script path. For paths inside Python code, the host checks each file request before
it claims the mount. Direct `py.command` and `py.exec` retain private access only.

Inspection requires shell access but receives no volume. Execution uses the same volume
as direct file calls. The pipeline driver denies `/tmp/` prefixes rather than use the
kernel's separate temporary storage.

## Laws and invariants

- **Authority.** Child views cannot restore omitted programs. A file check can fail at
  use even when inspection reports support.
- **Inputs.** No host environment, callback or process supplies a command. Shell
  assignments do not populate the utility environment.
- **Lifetime.** Closing the owner prevents further calls through its views.

## Alternatives

Delegating an unknown command to a host shell changes the program registry and the
resource boundary. The embedded executor rejects it instead.

## Verification

The [SDK cases](../../../bindings/ts/src/Shell.test.ts) check empty `env`, a denied
absolute read, shared file revisions and closure. They cover SDK behavior, not OS-level
process isolation.

```sh
# Exercise the scoped shell on Wasm.
pnpm --dir bindings/ts build:wasm
pnpm --dir bindings/ts test --run src/Shell.test.ts
```

## References

[Zig owner](../../../src/sdk/root.zig), [bridge](../../../src/files/bridge.zig),
[registry](../004-registry/README.md), [pipeline driver](../../../src/shell/pipeline.zig).

### Prior art

[POSIX.1-2024 §2.5.3][p]
describes shell variables from the environment. Starting empty here prevents ambient
host values from entering a script.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_05_03

[Specs](../../README.md)
