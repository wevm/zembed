# Specs

Each chapter defines a contract. Its research paper explains the design choices and tradeoffs.
Start with [the machine](core/000-overview/research/), [private storage](core/003-files/research/)
or [JavaScript](javascript/000-overview/research/). Each paper ends with the evidence behind it.

## Core

- [000 · Machine overview](core/000-overview/README.md)
- [001 · Kernel and jobs](core/001-kernel/README.md) and [HTTP transport](core/001-kernel/README.md#http-transport)
- [002 · Volume commits and the filesystem program](core/002-volume/README.md)
- [003 · File identity and storage](core/003-files/README.md)
- [004 · Publication and handoff](core/004-handoff/README.md)
- [005 · Durable store](core/005-store/README.md)
- [006 · Jobs and pipes](core/006-jobs/README.md)
- [007 · Frozen fork reviews](core/007-forks/README.md)
- [008 · Live mounts](core/008-mounts/README.md)
- [009 · Job recovery](core/009-recovery/README.md)
- [010 · Network dispatch and replay](core/010-network/README.md)

## Programs

### JavaScript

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
- [JS-032 · Sandbox](javascript/032-sandbox/README.md)
- [Host callbacks](core/001-kernel/README.md#authority)

### Shell

- [SH-000 · Shell and utilities](shell/000-overview/README.md)
- [SH-001 · Script grammar](shell/001-grammar/README.md)
- [SH-002 · Script admission](shell/002-admission/README.md)
- [SH-003 · Word expansion](shell/003-expansion/README.md)
- [SH-004 · Command registry](shell/004-registry/README.md)
- [SH-005 · Redirection](shell/005-redirection/README.md)
- [SH-006 · Pipeline scheduling](shell/006-pipelines/README.md)
- [SH-007 · Shell limits](shell/007-limits/README.md)
- [SH-008 · Host isolation](shell/008-isolation/README.md)
- [SH-009 · Recovery boundary](shell/009-recovery/README.md)
- [SH-010 · Utility dispatch](shell/010-utilities/README.md)
- [SH-011 · Selection](shell/011-selection/README.md)
- [SH-012 · Line filters](shell/012-lines/README.md)
- [SH-013 · Binary filters](shell/013-binary/README.md)
- [SH-014 · Scalar utilities](shell/014-scalars/README.md)
- [SH-015 · Write acknowledgments](shell/015-cursor/README.md)
- [SH-016 · Named snapshot views](shell/016-view/README.md)
- [SH-017 · File changes](shell/017-change/README.md)
- [SH-018 · Archives](shell/018-archives/README.md)
- [SH-019 · Finite filters and random choices](shell/019-misc/README.md)
- [SH-020 · Private metadata](shell/020-metadata/README.md)
- [SH-021 · Patches and blob IDs](shell/021-patch/README.md)

### Python

- [PY-000 · Python interpreter](python/000-overview/README.md)
- [PY-001 · Invocation](python/001-invocation/README.md)
- [PY-002 · Source](python/002-source/README.md)
- [PY-003 · Values](python/003-values/README.md)
- [PY-004 · Frames](python/004-frames/README.md)
- [PY-005 · Fuel](python/005-fuel/README.md)
- [PY-006 · Imports](python/006-imports/README.md)
- [PY-007 · Effects](python/007-effects/README.md)
- [PY-008 · Outcomes](python/008-outcomes/README.md)
- [PY-009 · A reply consumes one pending request](python/009-delivery/README.md)
- [PY-010 · Python libraries](python/010-library/README.md)
- [PY-011 · Portable Python checkpoints](python/011-continuations/README.md)

### Commands

- [Direct commands](core/001-kernel/README.md#direct-commands)
- [Network commands](core/010-network/programs.md)

### Filesystem

- [`os.fs` methods](core/002-volume/README.md#file-surfaces)

---

[Spec template](template.md)
