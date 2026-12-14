# 009. Recovery

**One stored owner reserves a kernel step before work and publishes its continuation before exposing output.**

## Motivation

A driver can stop between a pipe read and the next write. Recreating the command loses the read cursor. Saving the pipe alone loses bytes that the reader already holds. A crash can also erase the cost of a step unless the store records that cost first.

## Design

`Os.createStored` creates a job owner. `Os.restoreStored` claims its checkpoint. The separate [private file store](../005-store/README.md) uses `Os.restore` for files and edit receipts.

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

`ZJOB0002` binds the fixed registry, utility adapter, frame layout and pipe topology. The decoder rejects version 1 instead of interpreting the earlier copy loop as a utility continuation. The 180-byte header includes a SHA-256 digest over the remaining bytes. The store must authenticate those bytes and prevent rollback.

The copy body stores 37 bytes of scheduling state plus up to 4,096 input bytes. Each stage copies unchanged bytes, so a span of input represents each buffered read, the FIFO and retained stdout. The codec stores the read cursor separately from the byte count.

The first slot owns the job. The pipeline creates slots one and two once, with one pipe between them. A frame stores the phase, initial flag, program counter, EOF, last count and live input length. The image also records scheduler order, cumulative fuel and transferred bytes.

The registry contains no ambient programs. A caller must grant `cat` with bit 1 and `pipe` with bit 2. The pipeline requires both grants. Restore intersects permissions and ceilings. It refuses a missing stage or a ceiling below prior charges. It never acquires a host callback.

Both copies run the [tag 1 utility](../../../src/utils/jobs.zig) with no arguments. Its only live output offer equals the last read. The frame records the offer stage and acknowledgment count. The next poll advances the real utility cursor. The codec rejects partial offers and unknown stages.

Stored jobs receive no ambient files, environment, network or live stdin. Python can issue [manual file requests](#python-file-settlements). A host must reject unsupported requests, never route them to an installed executable.

### One JavaScript effect

Bit `16` permits a manual cell checkpoint. It grants no tool. The trusted host checks a single pending call and binds its destination within the authenticated machine. The owner saves an intent with the snapshot and the exact request bytes. It never runs source.

```text
  waiting cell -> intent -- fresh acceptance --> accepted
                    |                              |  |
           release and claim                       |  +-- reply --> recorded
                    |                              |
                    +--> intent                    +-- takeover --> uncertain
```

`acceptEffect` requires independent host approval of the machine, job, call number, tool, arguments and snapshot. Each SDK compares the full request against the fenced head. A fresh compare-and-swap charges one unit and permits one send. Conflict, replay and a lost acceptance reply permit none.

`getCell` reports an accepted call without a durable reply as `uncertain`. The original winner can record its reply until takeover. Takeover seals that uncertainty. It cannot revoke a winner's earlier send. The destination must fence delayed writes or the host must block conflicting work.

Only a recorded reply permits manual resolution. A crash after resolution can repeat local computation, never acceptance. No fork, automatic step or cancellation can duplicate or erase the call. The host retains the terminal head and enforces the VM's independent execution limits.

The cell body stores a positive 32-bit call number, a zero-padded 64-byte tool name and two 32-bit lengths in little-endian order. Snapshot bytes, argument bytes and any reply follow. Their respective limits are 16,384, 256 and 512 bytes. No field may be empty except an absent reply.

The decoder checks the envelope and UTF-8 JSON arguments. It rejects unpaired surrogate escapes. The host must verify the sole pending call against the manual cell before acceptance and delivery.

### One ordered batch

`checkpointBatch` saves a manual cell with two to eight pending calls. Required byte `32` selects this format, not a new grant. The host needs bit `16` and must check every pending call and approval against the snapshot.

`acceptBatch` compares the entire intent, including call order and snapshot. Only fresh publication permits dispatch. It charges one unit per call and moves the job from ready to accepted once. A batch permits no fork or second round.

`recordReply` appends one reply per call in receipt order. Takeover before the final reply seals the job as uncertain. Neither owner can retry the batch or deliver a partial result. Takeover after the final reply preserves the accepted job and its cursor without another dispatch.

`getBatch` returns all replies and a zero-based cursor. The host restores the snapshot and resolves only the next receipt. `advanceBatch` publishes the resulting snapshot and cursor together. A crash can repeat local resolution before publication. The last advance seals the job.

The body starts with four little-endian 32-bit integers: call count, cursor, reply count and snapshot length. Each call stores its unique positive number, padded tool name, argument length and JSON bytes. The snapshot follows, then each receipt stores its call number, length and reply bytes.

Call numbers and lengths use 32-bit little-endian integers. The tool, argument and reply limits match a single effect. Only a batch permits a snapshot of up to 20,480 bytes.

### Stored scripts

`Os.restoreStored` claims a job store, distinct from a file store. The store grants no program rights. Required mask `4` selects scalar Python and `8` selects a closed shell pipeline. A shell grant includes its local stages but never a separate top-level `cat` job.

Only admission accepts source, at most 4,096 bytes. The required mask selects one decoder before claim. A successful reservation pays for one interpreter step. The decoder checks completed steps against prior charges. An outstanding reservation cannot pay for progress in the saved head.

`ZPY00001` stores straight-line Python with at most 512 instructions. Restore compiles the stored source to reconstruct slot types, then loads the saved stack, locals and instruction pointer. It never executes the prefix. A runtime error seals a `failed` receipt with prior stdout.

`ZSL1` stores one literal `echo`, single-pass `printf` or stdin `cat`, optionally piped to `cat`. The shell rebuilds stage topology and loads saved process frames before the next child poll. It exposes stdout only at exit. Its limits include 128 polls, a 256-byte pipe and 8 MiB of scratch memory.

The host lends 50 KiB per call. Machine and job names occupy 128 bytes. The checkpoint and any admission input share the remaining 51,072 bytes. The host bounds compilation attempts, wall time and memory separately. Neither codec accepts live capabilities or retries uncertain effects.

### Python file settlements

The [file continuation](../../python/011-continuations/README.md) stores the next instruction or the exact pending file request. Grant mask 20 selects Python plus manual effects. Neither grant authorizes a file operation. The host authenticates the head and binds the invocation to the workspace, tenant, source and program revision.

An instruction reservation never permits dispatch. A pending request stops ordinary steps. Only a fresh reservation for that exact request permits one host call. The host checks the binding, operation, path and bytes before acceptance and fences the destination. File jobs cannot fork.

The settlement consumes that reservation and publishes the next frame in one exchange. Takeover of a reserved file request consumes an uncertain reply instead. It cannot reissue the request. Takeover of a reserved instruction loses one quantum as usual. An unaccepted request can transfer without dispatch.

### Scopes and forks

Scope narrows an idle or running machine by compare-and-swap. Fork reads a token and matching bytes, then publishes that snapshot only to an absent machine in the same store. A concurrent takeover after that read cannot change the snapshot. No transaction spans two machines.

Both operations intersect grants and cap total fuel at the lower ceiling. They retain all prior charges. The host authorizes each fork and bounds aggregate work across machines. A branch cannot inherit a host callback or a live mount.

## Laws and invariants

jxom approved R5–R7 and the clarification to R3 on 14 December 2026.

R denotes a rule of the job protocol. The model assumes linearizable storage, fresh tokens and host authorization. Progress requires a live driver and successful store calls.

- **R1. Only spawn starts a job. Only a ready owner can reserve, and only a reservation permits a checkpoint.** Inv `Reservation`. Mutation `spec:drop_checkpoint`, `code:drop_checkpoint`. Test `sim:recovery`.
- **R2. Only a ready owner can suspend. Only a claim restores a released job.** Inv `Handoff`. Mutation `spec:drop_claim`, `code:drop_claim`. Test `sim:recovery`.
- **R3. Authorized takeover keeps the charge for a lost instruction and returns ordinary work to ready if fuel remains. R7 governs accepted file requests.** Inv `Takeover`. Mutation `spec:drop_takeover`, `code:drop_takeover`. Test `sim:recovery`.
- **R4. Only a reservation permits finish. No event changes a terminal receipt.** Inv `FinalReceipt`. Mutation `spec:drop_finish`, `code:drop_finish`. Test `sim:recovery`.
- **R5. Only a ready owner can accept an effect. A reply or takeover seals a single effect. No later event sequence permits another acceptance.** Inv `SingleEffect`. Mutation `spec:drop_seal`, `code:drop_seal`. Test `sim:recovery`.
- **R6. Only the next receipt of a complete batch advances the cursor by one. The last advance seals the job.** Inv `OrderedDelivery`. Mutation `spec:drop_order`, `code:drop_order`. Test `sim:recovery`.
- **R7. Only fresh approval permits one file dispatch. A matching settlement consumes the reservation once. Takeover seals an approved request as uncertain.** Inv `FileReservation`. Mutation `spec:reopen`, `code:reopen`. Test `sim:recovery`.

## Alternatives

Serializing the entire kernel image would retain unused slots, uninitialized tails and machine layout. A generic adapter needs its own continuation codec and binding identity. Version 2 rejects that adapter rather than treating arbitrary host memory as portable state.

## Verification

The [lab](../../../tests/labs/recovery_lab.zig) walks all 2,491 edges in 349 model states. The model groups receipt collection into one transition and fixes receipt order at `3, 1, 2`. The simulation cuts takeover before each receipt and delivery and tests a 20,480-byte replacement snapshot.

The file branch models two requests and up to five charges. It counts dispatch permissions, not sends. The lab composes each file plan with the job transition. Witnesses reach two settlements and a lost instruction followed by uncertainty on the second request.

Lean assumes exact host checks, sufficient fuel and fresh request IDs. For arbitrary charges and IDs, no finite sequence of file actions can authorize a second dispatch or settlement for the same ID. Takeover preserves the charge and seals an approved request.

The recovery simulation cuts both sides of each publication in a Python append and read, for 96 cuts. A real file distinguishes a lost approval from a lost settlement. The host publishes the head in memory and checks the charge, terminal status, output and file contents.

[Lean](lean/Recovery.lean) proves reservation conservation, single acceptance and receipt immutability over finite event sequences. For any journal, cursor and finite sequence of attempts, successful deliveries form a prefix of the remaining receipts. Neither check proves SQLite durability or the binary codec.

The [simulation](../../../tests/sim/recovery.zig) cuts all four programs at 174 reservations and checkpoints. The [transfer test](dst/transfer.ts) compares suspended heads and resumed output across nine SDK pairs for each pipeline and script fixture. The [cell probe](../005-store/dst/order.ts) separately checks 36 delivery schedules.

The transfer test also kills each SDK after the parent flushes a batch head to disk. Six reply orders, three cursor positions and six cross-SDK directions yield 108 kills. Each replacement must propose the expected winner, receipt order and input order without dispatch.

The SQLite crash test kills the owner before it acknowledges either the first output or the next reservation. Both recover `A` and finish with `AB`. Only the lost reservation adds a charge, for totals of 12 and 13.

The [effect probe](../005-store/dst/cells.ts) exercises the host protocol on native and Wasm. The stored owner transfers recorded and lost replies across nine SDK pairs each. Each transfer preserves the original snapshot. Independent runs draw new entropy, so the test compares journal fields and resolved output across runs.

### Version 1 layout comparison

Kernel revisions `8a84bbb` and `d13f7fe` produced identical heads on native and Wasm. Each run filled unused ABI bytes with `0x55` or `0xaa`. Each program copied inputs of 4096, 0, 1, 2, 3, 255 and 4095 bytes in that order.

Each input byte at index `i` equals `(151*i + 65) mod 256`. Machine `m` ran job `j` with grants 3 and fuel 64. Each poll followed a release, claim and reservation. The check ran `cat` before `pipe`.

All eight runs produced 436 heads each. SHA-256 over concatenated heads: `86e31dc872205351030f3d0040a4103c9487a826b97ba3958f9315197a5994e4`. The `d13f7fe` kernel also passed all 140 cuts. This comparison tests wire stability, not every possible uninitialized read.

```sh
# Run from the repository root with the pinned tools.
zig build sim-recovery trace -Dpackets=recovery
zig build spec lab mutate -Dpackets=recovery -Dtla2tools="$JAR"
zig build mutants -Dpackets=recovery
zig build proofs -Dlean="$(which lean)"
zig build test:sdk:conformance
node specs/core/005-store/dst/cells.ts
node specs/core/005-store/dst/order.ts
pnpm --dir bindings/ts test --run src/Recovery.test.ts
```

## References

The [handoff contract](../004-handoff/) defines checkpoint boundaries. The [store contract](../005-store/) defines fresh publication. The [bridge](../../../src/recovery/bridge.zig) proposes a new head without store access.

### Prior art

[SQLite atomic commit](https://sqlite.org/atomiccommit.html) describes why a durable transition needs one transaction. The [benchmark](../../../bench/recovery/) compares two drivers at equal commit counts.

[RFC 5531, section 5](https://www.rfc-editor.org/rfc/rfc5531.html#section-5) explains why an absent reply cannot establish whether an operation ran. The journal separates permission to send from evidence of a result.
