# Specs

Start with the [Runtime overview](core/000-overview/README.md). Each chapter defines observable
behavior. Its research paper explains the choices and reports evidence. A model or prototype
alone does not establish SDK support.

## Runtime and tools

- [000 · Runtime overview](core/000-overview/README.md) covers ownership and state lifetime.
- [001 · Runtime execution](core/001-execution/README.md) defines [tools](core/001-execution/README.md#tool-admission), [scope](core/001-execution/README.md#scope), [cancellation](core/001-execution/README.md#cancellation), [limits](core/001-execution/README.md#limits) and [results](core/001-execution/README.md#results).
- [002 · Private volume](core/002-volume/README.md#current-sdk) exposes [filesystem methods](core/002-volume/README.md#file-surfaces).
- [003 · Private storage](core/003-files/README.md#current-private-storage) describes file data and space limits.
- [005 · Durable store](core/005-store/README.md) covers private files, edit receipts and network receipts across owners.
- [006 · Host ABI](core/006-host-abi/README.md) defines the core that every SDK drives by step and settle.
- [007 · Takeover and receipts](core/007-takeover/README.md) fences earlier owners and settles lost replies from evidence.
- [008 · Live mounts](core/008-mounts/README.md) fences a live workspace's owners and replays saved effect replies.
- [009 · Durable handoff](core/009-durability/README.md) names each call with a stable operation ID and applies a Hand's edits whole.
- [010 · Versioning](core/010-versioning/README.md) records the spec version, format and engine fingerprint in each checkpoint and refuses another release's.
- [011 · One budget](core/011-budget/README.md) lends a caller's fuel and heap to nested JavaScript, shell and Python runs alike and counts each as a level.

## JavaScript

- [JS-000 · JavaScript engine](javascript/000-overview/README.md)
- [JS-001 · Values](javascript/001-values/README.md)
- [JS-002 · Heap](javascript/002-heap/README.md)
- [JS-003 · Compiler](javascript/003-compiler/README.md)
- [JS-004 · Bytecode](javascript/004-bytecode/README.md)
- [JS-005 · Register stack](javascript/005-register-stack/README.md)
- [JS-006 · Function calls](javascript/006-function-calls/README.md)
- [JS-007 · Garbage collection](javascript/007-garbage-collection/README.md)
- [JS-008 · Shared realms](javascript/008-shared-realms/README.md)
- [JS-009 · Objects](javascript/009-objects/README.md)
- [JS-010 · Generators](javascript/010-generators/README.md)
- [JS-011 · Promises and the job queue](javascript/011-promises/README.md)
- [JS-012 · Modules](javascript/012-modules/README.md)
- [JS-013 · Fuel](javascript/013-fuel/README.md)
- [JS-014 · Transient tiering](javascript/014-transient-tiering/README.md)
- [JS-015 · Snapshots](javascript/015-snapshots/README.md)
- [JS-016 · Shape-delta compression](javascript/016-shape-delta-compression/README.md)
- [JS-017 · Embedding](javascript/017-embedding/README.md)
- [JS-018 · Cells](javascript/018-cells/README.md)
- [JS-019 · Dispatch](javascript/019-dispatch/README.md)
- [JS-020 · Instruction retry](javascript/020-instruction-retry/README.md)
- [JS-021 · Loop specialization](javascript/021-loop-specialization/README.md)
- [JS-022 · Reconstructive execution](javascript/022-reconstructive-execution/README.md)
- [JS-023 · Arrays and collections](javascript/023-arrays-and-collections/README.md)
- [JS-024 · Binary data](javascript/024-binary-data/README.md)
- [JS-025 · Numbers](javascript/025-numbers/README.md)
- [JS-026 · Strings](javascript/026-strings/README.md)
- [JS-027 · Regular expressions](javascript/027-regular-expressions/README.md)
- [JS-028 · JSON](javascript/028-json/README.md)
- [JS-029 · Realm images](javascript/029-realm-images/README.md)
- [JS-030 · Restore validation](javascript/030-restore-validation/README.md)
- [JS-031 · Prepared modules](javascript/031-prepared-modules/README.md)
- [JS-032 · Sandboxing](javascript/032-sandbox/README.md)

## Proposals

- [002 · Live workspaces](core/002-volume/README.md#live-workspaces) and [003 · Open files](core/003-files/README.md#open-files-and-cursors)
- [004 · Publication and handoff](core/004-handoff/README.md) and [005 · Store with live volumes](core/005-store/README.md#a-store-and-a-live-volume-proposal)
- [SH-000 · Shell and utilities](shell/000-overview/README.md), [direct commands](shell/000-overview/README.md#direct-commands) and [HTTP transport](shell/000-overview/README.md#http-transport)
- [PY-000 · Python interpreter](python/000-overview/README.md)
- [PY-001 · C API](python/001-c-api/README.md)

---

[Spec template](template.md)
