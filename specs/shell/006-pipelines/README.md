# SH-006. Pipeline scheduling

**A kernel job schedules the stages of one pipeline over bounded pipes.**

## Motivation

A producer can fill a pipe before its consumer runs. Blocking the entire job on that
write prevents the consumer from freeing space.

## Design

```text
root -> launch stages -> wait for children -> return last stage status
stage -> redirect -> collect input -> run utility -> drain output -> exit
```

The root connects adjacent stages before redirects. The kernel rotates through slots,
skips blocked reads and writes, and polls a stage when it can advance. The driver serves
a file request against the volume and completes it by slot and request ID.

Stages collect pipe input before utility execution unless a redirect or operand replaces
it. Utilities run synchronously, not one chunk per poll. Stages retain output across polls.
A broken pipe ends the writer with status 141. A pipeline `exit` ends only its stage.

## Laws and invariants

- **Transfer.** A writer drops only the acknowledged prefix. EOF requires a closed
  writer and an empty pipe.
- **Progress.** With fuel left and terminating utility and file calls, a blocked writer
  does not prevent a ready reader from taking its turn.
- **Status.** The last stage determines pipeline status regardless of exit order.

## Alternatives

Materializing every edge before launching the next stage removes short writes but
requires space for a whole result instead of one pipe per edge.

## Verification

The [SDK test](../../../tests/sdk/examples/shell.zig) compares input with output through two
`cat` stages across 32 payloads, including 4,095, 4,096 and 4,097 bytes. This checks
transfer around the pipe capacity, not all schedules.

```sh
# Run the seeded pipeline comparisons.
zig build test:shell
```

## References

[Stage driver](../../../src/shell/pipeline.zig), [scheduler](../../../src/kernel/root.zig),
[redirection](../005-redirection/README.md).

### Prior art

[POSIX.1-2024 §2.9.2][p]
places pipe connections before command redirects and defines last-stage status without
`pipefail`.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_09_02

[Specs](../../README.md)
