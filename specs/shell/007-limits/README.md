# SH-007. Shell limits

**Each request bounds source, parser work and storage independently of the private volume.**

## Motivation

Short scripts can expand large values or start many stages. A source limit alone cannot
bound the space for intermediate results.

## Design

```text
view memory -> fixed arena -> parse and inspect -> execute -> result
view fuel   -> source cost -> stages and expansion -> job and output
```

| Resource | Ceiling |
| --- | --- |
| Source | 65,536 bytes and strictly fewer bytes than fuel units |
| One parse | 1,024 commands, 8,192 word slots, 32 nested frames beyond the root |
| Inspection walk | 4,096 iterations, 34 frames including the root |
| Request arena | Smaller of the view memory limit and 8 MiB |
| Expanded word and each captured stream | 65,536 bytes each |
| Pipeline | 15 stages, 4,096 bytes per pipe |
| Pipeline stage | 65,536 bytes for input and file operands together, 128 file entries |

Execution subtracts source length, then charges one unit per selected stage and one per
substituted byte. The shell charges single-command file reads and bytes it sends.
Pipeline jobs consume the remaining budget as they run and report their cost.

For a list with Python, reserve 5 MiB of the view limit outside the shell arena.
Before each Python call, debit one stage and half the remaining fuel, capped at
10 million units for the interpreter. The command returns no unused fuel.
Charge both returned streams by byte.

A private or mounted Python read must fit a 256 KiB reply frame, including JSON escaping.
The first reply has 32 bytes of framing. Frame overflow stops the list before any
fallback branch. A guest exception instead sets the command status.

## Laws and invariants

- **Budget.** A new stage cannot replenish fuel. Fuel does not measure elapsed time
  or count each utility instruction.
- **Failure.** Explicit cap violations raise `Limit`. Allocation can fail with
  `OutOfMemory` before a structural cap. A truncated kernel result cannot count as success.

## Alternatives

Separate arenas per stage simplify accounting but require an additional aggregate cap.
The shared arena bounds the whole request without promising every maximum at once.

## Verification

The [SDK probe](../../../tools/shell_probe.zig) reports `Limit` and exits 2 for one byte
over the source ceiling. This does not measure peak host memory.

```sh
# Supply 65,537 bytes without a trailing newline.
zig build shell-probe
./zig-out/bin/shell-probe -c "$(printf '%65537s' '')"
```

## References

[Parser](../../../src/shell/parse.zig), [arena and walk](../../../src/shell/root.zig),
[fuel](../../../src/shell/execute.zig), [stage buffers](../../../src/shell/pipeline.zig).

### Prior art

[POSIX.1-2024 §2.8][p]
distinguishes shell errors from command status. The SDK reports its own resource errors
outside that status.

[p]: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#tag_19_08

[Specs](../../README.md)
