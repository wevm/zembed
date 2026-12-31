# 010. Versioning

**A checkpoint records its format, the Zembed spec version and the engine fingerprint, and a restore refuses one that another release wrote, before anything runs, with one error that names the reason.**

The [durability chapter](../009-durability/README.md) resumes a wait on the same build. This
chapter covers a wait that outlives a release. Zembed refuses such a checkpoint and never
migrates it. The harness then drains or replays the session from its own journal.

## Motivation

Zembed releases several times a day. Before this chapter, nothing told one release's
checkpoint from another's. A realm image hashed its heap but not the engine code, so a code
change could resume an old snapshot under new rules. A shell or Python checkpoint replays its
script, so an interpreter change surfaced as `Diverged` midway through the replay.

A host needs one answer before it restores: does this build resume these bytes? The answer
must hold without a hand bump for each engine change. It must also not refuse every
checkpoint on every release.

## Design

### Three fields

| Field | Changes when | Set by | Refusal |
| --- | --- | --- | --- |
| Format | The byte layout below changes | Hand, the fourth magic byte | `IncompatibleFormat` |
| Spec version | Behavior a guest or host observes changes | Hand, `SPEC_VERSION` in `src/abi/contract.blood` | `IncompatibleSpecVersion` |
| Fingerprint | The engine's representation or base realm changes | The build | `IncompatibleFingerprint` |

The spec version is separate from the package version. A release that changes no observable
behavior keeps it, however many packages it ships. Every SDK reads it from the contract:
`sdk.spec_version` in Zig, `Runtime.specVersion` in TypeScript, `zembed::SPEC_VERSION` in Rust
and `Bounds.specVersion` in Swift.

### What bumps the spec version

A change bumps the spec version when a checkpoint saved before it would resume to a different
result, call or charge. That covers these changes:

- **Fuel schedule.** What a run charges: which opcodes poll, loop fusion, match costs and native
  charges ([JS-013](../../javascript/013-fuel/README.md)).
- **Operation IDs.** The run's ID, the call numbers and the leaf numbering of
  [009](../009-durability/README.md#operation-ids).
- **Shell and Python calls.** The order, tool names and input encoding of the host calls a
  script makes, including a command or module that turns a host call into a local one.
- **Answer encoding.** The reply formats of each call kind, and the key of a recorded answer:
  SHA-256 of the kind's name, the tool name, a zero byte and the input.
- **Checkpoint format.** Any change to the layout below, which also bumps the format.

A faster path, a refactor or a new feature that no saved wait reaches keeps the version. Each
bump adds the fixtures of [the corpus](#a-corpus-of-old-checkpoints).

### What the fingerprint covers

The fingerprint is a 64-bit Wyhash of two digests the build derives. The first,
[`js.layout`](../../../src/js/engine/layout.blood), comes from the engine's types at compile time:

- **Opcodes.** Each opcode's name and number, operand format, stack effect and fuel poll.
- **Heap.** The cell kinds and classes, each extern struct's fields and offsets, and the flag
  bits that `heap.blood` and `vm.blood` declare as fixed-width integers.
- **Snapshot fields.** The fields of frames, handlers, paused runs and the realm that a
  snapshot writes, and the hand-bumped image and snapshot versions.

The second comes from [`jsimage`](../../../src/apps/jsimage/main.blood): a hash of the realm after
`builtins.js` and the cell prelude ran, before any library script. Every library's image grows
from that realm, so one value holds for each `-Dlib` selection. It covers the JavaScript
builtins, their compiled bytecode, the order of the native table and the heap layout.

The fingerprint leaves out function bodies, tuning constants typed `comptime_int`, the shell
and Python interpreters, and the library scripts. Hashing the source instead would refuse on
every release. Of 733 commits since 12 Dec 2026, 346 touched `src/shell` and 22 touched
`src/cell/prelude.js` (`git log`). A library script still binds a snapshot through its base
image hash, and a mismatch there reads as `StaleSnapshot`, a change of host configuration.

A JavaScript tool's locale files bind a snapshot the same way. A snapshot of a runtime with
supplied locales ends with each file's 16-byte tag and its header's SHA-256, then the count
and the magic `ZEMBLOC1`. A restore compares the list with its runtime's files and refuses
with `StaleSnapshot` at the first saved tag that differs or is missing, then at the first new
tag. The refusal reads `locale TAG differs`, `locale TAG missing` or `locale TAG extra`, and
`zembed_runtime_refusal` returns it. A snapshot of a runtime without locales carries no
trailer, so its bytes and the checkpoint corpus stay unchanged. A native runtime given
`locales.builtin` writes the same entries as one given the 59 files by hand, so its snapshots
move to a Wasm runtime given those files.

A lone shell or Python root replays its script and depends on no engine layout. Its checkpoint
records fingerprint 0, which every build accepts. Any frame that holds a JavaScript realm
makes the checkpoint record the build's fingerprint. A setup image's stamp records it too,
and `checkImage` refuses another build's image with `InvalidImage`.

### Checkpoint format 5

All integers are little-endian. A string is a `u32` byte length, then the bytes. A flag is one
byte, 0 or 1, and an optional value follows its flag only when the flag is 1.

```text
 offset  size  field
 0       3     magic "ZCP"
 3       1     format, ASCII '5'
 4       4     spec version
 8       8     fingerprint, 0 without a realm
 16      4     frame count N, at least 1
 20      ...   N frames, root first, each parent before its children
 end-32  32    SHA-256 of every byte before it
```

Each frame holds these fields in order:

| Field | Encoding |
| --- | --- |
| Binding | 32 bytes: SHA-256 of the grants, environment, custom tools and mounts |
| Workspace | String: the private volumes, empty in child frames and stored runtimes |
| Run | String: the root's run ID, empty in child frames |
| Parent, call | `u32` each: the parent frame and the call that spawned this one, 0 at the root |
| Loan | Flag, then `u64` fuel the parent lent |
| Links | `u32` count, then a local and a remote call ID, `u32` each |
| Next leaf | `u32` |
| Deterministic | Flag |
| Memory | `u32` heap bytes |
| Timers | Byte: 0 automatic, 1 manual |
| Settled | `u64` |
| Calls, bytes, remaining | `u32`, `u64`, `u32`: the meter |
| Pending | `u32` count, then each call ID as `u32` |
| Output | `u32` count, then a tag (0 text, 1 image, 2 audio) and its strings |
| Logs | `u32` count, then a level (0 debug, 1 error, 2 info, 3 log, 4 warn) and a string |
| Stored | `u32` count, then a key and a value string |
| Answers | `u32` count, then each answer below |
| Scripts | `u32` count, then each script below |
| Realm | String: a JavaScript snapshot ([JS-015](../../javascript/015-snapshots/README.md)), empty for an interpreter root |

A call is its ID as `u32`, its tool and input strings, an omitted flag, and a timer flag with
its delay as `u32`. An answer is a call, the value string, a message flag and string, a time
flag with an `f64`, a sync flag, and a `u32` count of clock readings, each an `f64` and a
`u32`. A script is its language (0 shell, 1 Python), its parent call as `u32` (0 for none),
its input string, its leaf call, its kind (0 command, 1 value, 2 file, 3 load) and its history:
a `u32` count of answer keys, each 32 bytes, a failed flag and the reply string.

### Order of checks

A restore reads the header before anything else, in this order:

1. Bytes that do not start with `ZCP` fail with `InvalidSnapshot`.
2. Another format byte fails with `IncompatibleFormat`. The format decides where the checksum
   lies, so this check comes before it.
3. A short, oversized or damaged checkpoint fails with `InvalidSnapshot`.
4. Another spec version fails with `IncompatibleSpecVersion`.
5. A nonzero fingerprint other than the build's fails with `IncompatibleFingerprint`.
6. A fingerprint that disagrees with the frames, 0 beside a realm or nonzero without one, fails
   with `InvalidSnapshot`.
7. A changed binding or workspace fails with `StaleSnapshot`, as before.

The checksum detects damage, not substitution. A host authenticates checkpoints it stores.

### One error per SDK

The C ABI reports each reason as its own status, in the `incompatibilities` table of the
contract. Each SDK raises one error that carries the reason:

| Status | Zig | TypeScript | Rust | Swift |
| --- | --- | --- | --- | --- |
| 48 | `error.IncompatibleFormat` | `reason: 'format'` | `Incompatibility::Format` | `.format` |
| 49 | `error.IncompatibleSpecVersion` | `reason: 'spec-version'` | `Incompatibility::SpecVersion` | `.specVersion` |
| 50 | `error.IncompatibleFingerprint` | `reason: 'fingerprint'` | `Incompatibility::Fingerprint` | `.fingerprint` |

Zig groups the three in `sdk.Incompatible`. TypeScript throws `Errors.IncompatibleError` with
code `incompatible`. Rust returns `Error::Incompatible(reason)`, and Swift throws
`HostError.incompatible(reason)`.

### A corpus of old checkpoints

[`tests/checkpoints`](../../../src/sdk/release_tests.blood) keeps the checkpoints each release
wrote: a JavaScript cell, a shell script, a Python script and a cell with private files. A
directory `v<spec>` holds one spec version's fixtures, and `zcp4` holds the format before this
chapter. The header decides each fixture's outcome by the order above. A fixture this build
accepts must resume and finish with the result its scenario states by hand.

The directory of the current spec version must hold every scenario. A spec bump therefore
fails the check until `ZEMBED_CHECKPOINTS_WRITE=1 repo run checkpoints` writes the new fixtures. A
JavaScript fixture whose fingerprint differs checks the refusal instead. The same command
refreshes it when a change should resume it again.

## Laws and invariants

1. **Refuse before running.** A restore that refuses another release's checkpoint runs no
   instruction, issues no call and changes no file.
2. **Name one reason.** Format outranks the spec version, which outranks the fingerprint.
3. **Resume within a version.** A checkpoint with this build's format and spec version, and
   with fingerprint 0 or this build's, resumes to the result the same build reaches.
4. **No hand bump for layout.** A change to an opcode, a heap layout or the base realm changes
   the fingerprint without an edit to any version number.

## Alternatives

- **Migrate old checkpoints.** A reader per old format would grow with each release and need
  its own tests. jxom chose refusal, since a harness can replay from its journal.
- **Freeze breaking changes.** Rejected for now. The versions make each break visible instead.
- **Hash the source tree.** Every release changes some file, so every checkpoint would refuse.
- **Fingerprint shell and Python checkpoints.** Their interpreters change in most commits. The
  spec version and the corpus guard their call order instead.

## Verification

| Claim | Check | Evidence |
| --- | --- | --- |
| Each SDK names the reason | `test:sdk:conformance` ([parity](../../../tests/sdk/parity.ts)) | Conformance-tested: JavaScript and shell checkpoints with each changed field, in every SDK |
| Header order and fingerprint presence | Zig binding's suite, `checkpoint: refuse another release's format, spec version and fingerprint by name` | Conformance-tested on the default and Node images |
| Old checkpoints resume or refuse | `repo run checkpoints` | 8 fixtures: 4 resumed at spec version 1, 4 refused by format |
| A stamp binds its build | TypeScript `Image.test.ts` | A changed fingerprint byte reads as `invalid-image` |
| A snapshot binds its locale files | `test:sdk:conformance` ([parity](../../../tests/sdk/parity.ts)) | Conformance-tested: differs, missing and extra across every SDK pair |
| The fingerprint is target-independent | `js.layout` on x86_64 Linux, aarch64 macOS and wasm32-wasi, Debug and ReleaseSmall | Equal digests on all five builds |

Planted bugs, applied by hand and reverted:

- Without the format check, `zcp4/files.zcp` refused by fingerprint, and the corpus check
  failed with `WrongRefusal`.
- Reordering the shell command call's input to put `cwd` first made `v1/shell.zcp` fail with
  `Diverged`. Such a change needs a spec bump and new fixtures.

## References

- [Checkpoint writer and reader](../../../src/sdk/machine.blood), `Checkpoint`
- [Frame encoding](../../../src/sdk/frame.blood)
- [Engine digest](../../../src/js/engine/layout.blood) and [cell fingerprint](../../../src/cell/cell.blood)
- [Contract](../../../src/abi/contract.blood), statuses and `incompatibilities`
- [JS-015 Snapshots](../../javascript/015-snapshots/README.md) and [JS-029 Realm images](../../javascript/029-realm-images/README.md)

### Prior art

- [Protocol Buffers' wire compatibility rules](https://protobuf.dev/programming-guides/proto3/#updating) separate a format change from a field change, as the format byte and spec version do here.
- [Ethereum's fork identifier, EIP-2124](https://eips.ethereum.org/EIPS/eip-2124) lets two nodes refuse each other up front from a checksum of the rules they run, as the fingerprint does for engine builds.
