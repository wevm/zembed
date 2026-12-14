# Specs

- [000 · Overview](000-overview/README.md)
- [001 · Values](001-values/README.md)
- [002 · Heap](002-heap/README.md)
- [003 · Compiler](003-compiler/README.md)
- [004 · Bytecode](004-bytecode/README.md)
- [005 · Register stack](005-register-stack/README.md)
- [006 · Function calls](006-function-calls/README.md)
- [007 · Garbage collection](007-garbage-collection/README.md)
- [008 · Shared realms](008-shared-realms/README.md)
- [009 · Objects](009-objects/README.md)
- [010 · Generators](010-generators/README.md)
- [011 · Promises and the job queue](011-promises/README.md)
- [012 · Modules](012-modules/README.md)
- [013 · Fuel](013-fuel/README.md)
- [014 · Transient tiering](014-transient-tiering/README.md)
- [015 · Snapshots](015-snapshots/README.md)
- [016 · Shape-delta compression](016-shape-delta-compression/README.md)
- [017 · Embedding](017-embedding/README.md)
- [018 · Cells](018-cells/README.md)
- [019 · Dispatch](019-dispatch/README.md)
- [020 · Instruction retry](020-instruction-retry/README.md)
- [021 · Loop specialization](021-loop-specialization/README.md)
- [022 · Reconstructive execution](022-reconstructive-execution/README.md)
- [023 · Arrays and collections](023-arrays-and-collections/README.md)
- [024 · Binary data](024-binary-data/README.md)
- [025 · Numbers](025-numbers/README.md)
- [026 · Strings](026-strings/README.md)
- [027 · Regular expressions](027-regular-expressions/README.md)
- [028 · JSON](028-json/README.md)
- [029 · Realm images](029-realm-images/README.md)
- [030 · Restore validation](030-restore-validation/README.md)
- [031 · Prepared modules](031-prepared-modules/README.md)
- [032 · Sandbox](032-sandbox/README.md)

## Proposed Os contracts

These chapters specify a sibling of `Runtime`. They do not describe a released SDK.

- [033 · Kernel and jobs](033-kernel/README.md)
- [034 · Volume commits and file tools](034-volume/README.md)
- [035 · File identity and storage](035-files/README.md)
- [036 · Publication and handoff](036-handoff/README.md)
- [037 · Durable store](037-store/README.md)

### First implementation gate

Start with a guarded private edit, without a scheduler or interpreter. A pure Zig step decides
the edit. The host stages blocks and publishes the [receipt](037-store/README.md#private-edit-receipts)
with the root. Use `memory()` for handoff and `sqlite(db)` for process loss.

Run [both lost-reply histories](037-store/dst/edit.ts) through Zig, Rust and TypeScript on
native and Wasm hosts. Require the original answer without a second edit. Race two restores,
revoke a grant, exhaust storage and remove a block. Measure recovery time, retained space and
bytes written per 4 KiB edit.

### Implementation order after the first edit

1. **File tools.** Add scoped byte and text operations, shared handles, quotas and private
   branches. Run the [packed SDK case](../tests/sdk/os.ts) without an interpreter.
2. **Live volumes.** Check all [four store and mount combinations](033-kernel/README.md#stores-and-mounts).
   Attach one Nanocode worker at `/w`. Require true append and guarded edits on that worker.
   Refuse a cross-volume patch before any write.
3. **Recovery with peers.** Reject a changed binding before claiming ownership. Reproduce
   [the peer write](037-store/dst/cells.ts) through the adapter. Require the original result
   `AB`, a fresh read of `ABC` and no second append.
4. **Jobs and pipes.** Preserve waits, charges, accepted byte counts and delivery order.
   Require the [same next edit](037-store/dst/order.ts) after transfer and one winning owner.
5. **Optional programs.** Connect JS, then psh with utilities and RustPython. Measure each
   pack separately. Admit durable work only with a portable continuation for every child.

[Spec template](template.md)
