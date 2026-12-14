# SH-009. Recovery boundary

**A stored list restores its cursor and resolves each `/w` wait through the original worker journal.**

## Motivation

A missing result does not establish that a script made no changes. Repeating a call
can duplicate file effects.

## Design

```text
preflight -> rejection                         no script effects
          -> dispatch -> file changes -> error  earlier changes can remain
                      -> normal exit           byte streams and status
```

`shell.advance` first admits the whole script without dispatch. Each later slice
rechecks admission and advances one group by up to 4,096 child polls. It returns
a checkpoint, a checkpoint with one file intent, or a terminal result.

`ZSH00001` binds the source, tenant, workspace, job, ordered grants, access roots,
fuel, memory and pipe width by SHA-256. The host supplies those inputs again.
The stored shell uses a separate key from `ZJOB0002` and needs no cell image.

The driver rebuilds topology and expands the active group from its entry variables.
It restores live bytes, status, fuel, stream cursors and pending replies. A slice
uses at most 8 MiB of arena space and writes at most 4 MiB to a separate host buffer.

```text
admit -> publish head -> poll -> publish intent -> dispatch once
                           ^                          |
                           +---- durable receipt <----+
                                 no receipt -> Uncertain
```

The store must fence each publication by generation and authenticate the current
digest independently of checkpoint bytes. A digest alone cannot prevent rollback.
Only the owner that wins publication can dispatch, under the bound access roots.

The intent carries little-endian 32-bit slot, increasing request id, kind
(read 0, write 1, append 2) and length-prefixed path and data. Paths fit 4,096 bytes.
Data and read replies fit 65,536 bytes. A receipt names the digest, slot and id.

### Stored lists bind the original workspace

`sh.advance` consumes one [trusted store](../../core/009-recovery/) head. Absence starts
a new list. Each new head needs an atomic compare and exchange against the loaded token.
A conflict, replay or uncertain publication stops the call. A terminal head returns
both streams and status without a claim or publication.

The [bridge](../../../src/shell/checkpoint.zig) prefixes `ZSH00001` with a 32-byte SHA-256
digest of the remaining bytes and a little-endian 32-bit replacement revision.
The store authenticates the head. A checksum alone neither authenticates it nor prevents rollback.

The binding also covers provider, incarnation, read and write rights and the worker byte cap.
Hosts sort the explicit shell program set before admission. The source and each stream
fit 64 KiB. Private paths and namespace operations fail admission before any prefix runs.

```text
load -> validate -> local progress -> CAS -> return
                 -> saved wait -> claim -> exact journal request -> CAS
                 -> terminal -> return saved output
```

Only a wait from the loaded head permits a claim. The [worker](../../core/008-mounts/)
checks the epoch and the exact request. The lowercase hex digest identifies the effect
across claims. A fresh journal slot admits it once. A saved slot returns its receipt.
An unresolved slot returns `uncertain`.

For `>`, zero without a create marker requests a lookup. The next head retains a
positive revision for replacement or prefixes the script head with `C` for creation.
Both choices change the digest. The journal must replay a missing lookup even after a
peer creates the file. Only the original receipt can settle a write after a peer update.

The host must reserve a unique job key per invocation and retain both stores.
Recovery excludes loss of the trusted store or the authoritative journal.

### Live waits retain one call

The [driver](../../../src/shell/live.zig) retains the job and pending slot in the
call's 8 MiB arena. The first live request claims one epoch. The host releases
the owner lock before worker calls. Each bridge handle retains up to eight waits.

The bridge consumes a token once on reply or abandonment. Each request uses a fresh
effect id. A worker failure ends the call without retry, rollback or fallback.
The host cannot restore this wait after a crash.

Unlike Nanocode, a simple stdout redirect can publish the final bytes in one mutation.
Other redirects and file operands can observe an earlier open. Those opens remain
separate effects. Append can create a file. A redirect replaces the observed revision
or creates the file only if the path remains absent.

Python `open` in `w` mode truncates at the observed revision. On a missing file it
requires atomic create. A peer create raises `Conflict`. A worker without this operation
raises `Unsupported`. Both errors stop the list before the next command.

Mode `a` opens with an empty append. In both modes each later `write` appends separately,
so a peer append after open survives. A missing read instead raises `FileNotFoundError`
inside Python and permits shell status handling.

### Local jobs have no effects

`shell.local` fits a narrower `ZSL1` body in 12,288 bytes. The outer owner must
authenticate that body and grant bit 8. `start` accepts up to 4,096 source bytes:
literal `echo`, single-pass `printf` or stdin `cat`, optionally piped to stdin `cat`.

`advance` commits one poll in place. The first poll launches the pipeline.
The driver caps execution at 128 polls and uses a 256-byte pipe. `valid` checks
the body, exit flag and charge floor. `output` borrows terminal stdout from the body.

## Laws and invariants

- **Result.** A nonzero guest exit still returns stdout, stderr and status. An SDK
  error after dispatch does not roll back earlier volume operations.
- **Retry.** Another `exec` starts a new script. A live owner shares its private files
  across calls, not shell variables or a delivery record.
- **Loss.** A caller cannot infer a safe replay point from source and inspection alone.
  The shell offers no crash recovery guarantee for that volume.
- **Resume.** A restored intent consumes its matching receipt or stops. Only the worker
  journal can authorize the first dispatch of an absent request.
- **Pipes.** The head stores FIFO bytes and the unacknowledged write suffix.
  Changing the poll budget preserves total charges and output for a fixed pipe width.

## Alternatives

A kernel snapshot alone omits the driver's borrowed slices. Replaying source reconstructs
control flow only by issuing effects again.

## Verification

The [transfer suite](../../../tests/sdk/shell-transfer.ts) compares checkpoint bytes and
worker requests across all nine ordered Zig, Rust and TypeScript pairs. It kills an owner
after publication, changes the file and checks receipt identity, conflicts and uncertain writes.

`zig build test:shell` replaces owners across six pipe widths and six poll budgets.
The [exchange](../../../tests/sim/shell_exchange.mjs) compares native and Wasm heads
after each slice. A SQLite writer commits the append and receipt, then dies by SIGKILL.
The test resumes with and without that receipt.

The [SDK probe](../../../tools/shell_probe.zig) prints `AA` after two appends.

```sh
# Repeat an append against the same private file.
zig build shell-probe
./zig-out/bin/shell-probe -c 'printf A >> log; printf A >> log; cat log'
```

## References

[Call lifetime](../../../src/shell/root.zig), [driver state](../../../src/shell/pipeline.zig),
[admission](../002-admission/README.md).

### Prior art

Nanocode `3bd6e6f9`, `crates/patches/psh/crates/psh-engine/src/exec.rs:364-386`,
short-circuits lists left to right. Its `crates/runtime/workspace/src/worker.rs:23-39`
uses one-shot replies. Stored lists require the additional exact journal for recovery.

[POSIX.1-2024 §2.7.3][p]
defines append at the end of the file, which makes repeated writes observable.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_07_03

[Specs](../../README.md)
