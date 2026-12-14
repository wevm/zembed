# 009. Recovery

**One stored owner reserves a kernel step before work and publishes its continuation before exposing output.**

## Motivation

A driver can stop between a pipe read and the next write. Recreating the command loses the read cursor. Saving the pipe alone loses bytes that the reader already holds. A crash can also erase the cost of a step unless the store records that cost first.

## Design

The stored owner accepts one top-level job and retains its terminal receipt. `cat` copies finite input. `pipe` connects two copies through a bounded kernel FIFO. The downstream reader consumes one byte before it requests the remainder.

```text
  machine ID + fresh token             host store
           |                                |
      ready, cost n --- reserve by CAS ---> reserved, cost n + 1
                                            |
                                     one kernel poll
                                            |
      next ready or receipt <--- publish by CAS
```

The host compares and swaps the head by token. Only fresh success grants the next operation. A release publishes the current continuation and revokes the old owner. A crash takeover requires separate authorization. It preserves every charge, including a reservation without a matching checkpoint.

The host supplies the machine name within an authenticated tenant. The default name is `default`. Machine and job names contain 1 to 64 ASCII letters, digits, underscores or hyphens. A different machine name, incompatible version or damaged digest fails validation before claim.

### Portable image

`ZJOB0001` binds the fixed registry, frame layout and pipe topology. The 180-byte header includes a SHA-256 digest over the remaining bytes. The store must authenticate those bytes and prevent rollback. A checksum alone provides neither guarantee.

The body stores 37 bytes of scheduling state plus up to 4,096 input bytes. Each stage copies unchanged bytes, so a span of input represents each buffered read, the FIFO and retained stdout. The codec stores the read cursor separately from the byte count.

The first slot owns the job. The pipeline creates slots one and two once, with one pipe between them. A frame stores the phase, initial flag, program counter, EOF, last count and live input length. The image also records scheduler order, cumulative fuel and transferred bytes.

The registry contains no ambient programs. A caller must grant `cat` with bit 1 and `pipe` with bit 2. The pipeline requires both grants. Restore intersects permissions and ceilings. It refuses a missing stage or a ceiling below prior charges. It never acquires a host callback.

Stored jobs support no file, environment, network, external operation, fork or live stdin. A host must reject unsupported requests, never route them to an installed executable. The separate cell journal retains responsibility for outstanding replies and their delivery order.

## Laws and invariants

R denotes a rule of the job protocol. The model assumes linearizable storage, fresh tokens and host authorization. Progress requires a live driver and successful store calls.

- **R1. Only spawn starts a job. Only a ready owner can reserve, and only a reservation permits a checkpoint.** Inv `Reservation`. Mutation `spec:drop_checkpoint`, `code:drop_checkpoint`. Test `sim:recovery`.
- **R2. Only a ready owner can suspend. Only a claim restores a released job.** Inv `Handoff`. Mutation `spec:drop_claim`, `code:drop_claim`. Test `sim:recovery`.
- **R3. An authorized takeover returns a ready or reserved job to ready after the host pays any reservation.** Inv `Takeover`. Mutation `spec:drop_takeover`, `code:drop_takeover`. Test `sim:recovery`.
- **R4. Only a reservation permits finish. No event changes a terminal receipt.** Inv `FinalReceipt`. Mutation `spec:drop_finish`, `code:drop_finish`. Test `sim:recovery`.

## Alternatives

Serializing the entire kernel image would retain unused slots, uninitialized tails and machine layout. A generic adapter needs its own continuation codec and binding identity. Version 1 rejects that adapter rather than treating arbitrary host memory as portable state.

## Verification

The [lab](../../../tests/labs/recovery_lab.zig) walks all 252 edges in 36 model states. [Lean](lean/Recovery.lean) proves reservation conservation and receipt immutability over finite event sequences. Neither check proves SQLite durability or the binary codec.

The [simulation](../../../tests/sim/recovery.zig) cuts both programs at reservations and checkpoints. The [transfer test](dst/transfer.ts) compares suspended heads and resumed output across nine SDK pairs. The [cell probe](../005-store/dst/order.ts) separately checks 36 delivery schedules.

```sh
# Run from the repository root with the pinned tools.
zig build sim-recovery trace -Dpackets=recovery
zig build spec lab mutate -Dpackets=recovery -Dtla2tools="$JAR"
zig build mutants -Dpackets=recovery
zig build proofs -Dlean="$(which lean)"
zig build test:sdk:conformance
```

## References

The [handoff contract](../004-handoff/) defines checkpoint boundaries. The [store contract](../005-store/) defines fresh publication. The [bridge](../../../src/recovery/bridge.zig) proposes a new head without store access.

### Prior art

[SQLite atomic commit](https://sqlite.org/atomiccommit.html) describes why a durable transition needs one transaction. The [benchmark](../../../bench/recovery/) compares two drivers at equal commit counts.
