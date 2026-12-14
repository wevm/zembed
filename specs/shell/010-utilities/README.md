# SH-010. Utility dispatch

**A utility consumes literal arguments and explicit byte grants, without a host process.**

## Motivation

A program name does not establish which options, operands or resources a host supports.
An inspection must reject unsupported operations before a script writes its first byte.

## Design

```text
name + argv -> grammar -> host policy -> bounded call -> status and bytes
                              |                |
                         private paths    explicit grants
```

The [dispatcher](../../../src/utils/root.zig) covers 92 of 97 reference names, including zero sleep.
Kernel stages cover the other five names and positive sleep. Only dedicated hosts can install files with modes.
Count aliases separately. No name implies full flag parity.

Four extra builtins supply `echo [-n]`, `printf` with string conversions, `true` and `false`.
`cat` concatenates literal keys and stdin at `-`. `env` and `printenv` list only supplied entries.
`printenv NAME` requires that name. Neither program launches another command.

Five extra names read virtual facts: `hostname`, `id`, `nproc`, `uname` and `whoami`.
Each prints the matching value and a newline. `which` searches the supplied command list only.
`date [-u] [-d @SECONDS] FORMAT` prints UTC seconds, date or time with `+%s`, `+%F` or `+%T`.
Without `-d`, it requires the `date` fact in seconds. Accept 0 through 253402300799.

`supportsOptions` checks grammar, never authority. `inputFile` identifies a single trailing
file operand for selected line filters and selectors when the shorter form accepts stdin.
The host checks that path before execution. It must reject modes it cannot serve.

The direct call takes up to 4096 arguments of at most 1 MiB each and 16 MiB of stdin.
It borrows caller storage for disjoint inputs, targets, scratch and both outputs.
`Missing`, `Unsupported`, `Denied` and `Limit` distinguish dispatch failures from exit statuses.

The [job adapter](../../../src/utils/jobs.zig) uses a 64 KiB process slot. `cat` streams stdin.
Other filters buffer up to 16 KiB each of input and output, with 1024 diagnostic bytes.
File requests cover one input or one `tee` or `sponge` destination. No host subprocess runs.

With `sh()`, all three SDKs expose 65 job names, including four extra builtins.
The [binary filters](../013-binary/README.md), `factor`, `numfmt` and `tsort` take no host grants.
Binary filters accept stdin only. Decompression borrows a 64 KiB stack window during the poll.
Scopes can remove any of these names or lower fuel and output limits.

### Optional stages

The SDKs register [process stages](../../../src/utils/process.zig) through `jobs.program` with `sh()`.
The kernel checks literal children against the scoped registry before dispatch and again at spawn.
Neither an external command nor a callback with the same name can replace a built-in child.

- **yes** repeats a line of at most 8192 bytes until cancellation, a broken pipe or a job limit.
- **xargs** buffers 16 KiB and runs `echo`, `true` or `false` sequentially.
  It accepts `-0`, `-r` and `-n N` with up to 128 arguments per child, including the prefix.
  Plain input rejects quotes, escapes and NUL before the first child.
- **sleep** sums decimal durations up to one day with suffixes `s`, `m`, `h` or `d`.
- **timeout** and **gtimeout** wrap one `sleep`, `true` or `false` at the root.
  Zero disables the deadline. Expiry returns 124. No signal or external process runs.

Positive sleeps and both wrappers require `permissions.clock`. Each job starts a fresh
[driver](../../../src/kernel/timer.zig) at zero. `limits.timerMs` caps the timer horizon at one day by default.
Scopes can lower the ceiling or revoke the clock. Portable jobs reject timers.

The SDKs wait for `wake_ns` only when no other stage can run. Cancellation interrupts the wait.
The driver advances by the requested interval only. Scheduler delays do not consume the timer budget.

Register [install](../../../src/utils/install.zig) only on a dedicated nonportable root host.
Grant the source read, exclusive destination creation and mode change separately before execution.
Resolve both leaf names beneath a private directory without symlinks. Default to `0755` or use `-m OCTAL`.
Apply permissions on the open file and return the observed bits as a little-endian `u16`.
Clean up partial files on failure. A plain write cannot confirm success.

## Laws and invariants

The host intersects parent grants and ceilings at each scope, job, fork and restore.
It validates restored state and binds it to the original program and principal before dispatch.
No job image grants access. The host supplies current environment entries at each poll.

Each file request requires a fresh check of its resolved target and operation.
Record the request ID and outcome durably before delivery. Never repeat an uncertain mutation.
Save pipe and pending count with the [cursor](../015-cursor/README.md).

## Alternatives

Executing a local binary would inherit host authority and make results depend on installation.
Whole-input calls simplify bounded sorting but cannot suspend inside a comparison.
Input byte charges alone do not bound CPU time. Hosts must enforce independent work limits.

## Verification

Run `zig build test-utils` for the [example](../../../examples/utils.zig) and the
[native cut](../../../tests/sim/utility_cut.ts). The latter transfers one stream after SIGKILL
to a fresh Wasm instance. It does not transfer a whole job or a durable store.

Run the [job simulation](../../../tests/sim/utils.zig) in a checkout with the kernel:

```sh
# Move each pipeline after every step at pipe capacities 1 through 16.
zig run --dep kernel --dep utility_jobs -Mroot=tests/sim/utils.zig \
  -Mkernel=src/kernel/root.zig --dep kernel --dep utils \
  -Mutility_jobs=src/utils/jobs.zig -Mutils=src/utils/root.zig

# Exercise the optional stages with virtual and real clocks and a private file.
zig build test-utils
```

The [SDK examples](examples/) require the shell SDK. Each runs the same numeric sort and
removes `sort` in a child scope. This checks one pipeline, not every utility or transfer pair.

## References

- [Host duties](../../../site/src/content/utilities.md) describe grants and isolation.
- [Shell](../000-overview/README.md) owns inspection and routing.

### Prior art

The [registry](https://github.com/nanocodexyz/nanocode/blob/3bd6e6f9e1b4343e962145e738f57ea18c12ac04/crates/patches/psh/crates/psh-utils/src/lib.rs#L98-L620)
defines 83 entries and 97 names for comparison. A match on a name alone does not qualify a replacement.
