# Portability

A snapshot taken on one host resumes on another, native or WebAssembly. A harness can suspend a cell in a TypeScript worker and finish it in a Zig or Rust service, or the reverse.

A snapshot holds no pointers. Heap cells refer to each other by their offset from the base of the heap, and every field goes out as little-endian words of a fixed width. The bytes therefore mean the same thing on a native host and in WebAssembly, whatever address each host gives the heap.

A snapshot records only the differences from the JavaScript image the cell started from. The reader restores that image first and requires the restored realm to hash as the writer's did. Restore refuses a snapshot from a different image with `invalid-snapshot`.

|Keep available|Why|
|---|---|
|The library build that wrote the snapshot|A new build can change the snapshot format or the guest image.|
|The JavaScript image, including its `lib` selection|The reader rebuilds the realm from it before applying the differences.|
|For a [custom image](#images), the same scripts in the same order and the same contract ID|These define the image and the meaning of its tool calls.|

Keep the original library, image and contract until all outstanding work finishes. Change the contract ID whenever the meaning of a tool call changes, so an old snapshot cannot resume against new semantics.

Move the raw bytes through the SDK: `snapshot()` in TypeScript and Rust, or `snapshot(writer)` in Zig. On the receiving host, restore with `js.restore` or `js.session.restore` and bind its tools there. The [cell process](#cli) carries the same bytes as base64.

A snapshot carries the pending calls but not the grants, the journal position or the answers. Check the run's identity and grants before restoring, and settle each pending call once. If restore fails, never start the original script again: the [recovery](#recovery) page covers that case.

> **Validation**
>
> A snapshot arrives from outside the process, so restore trusts none of it. It checks a checksum, every count and offset, and the heap's structure before any instruction runs.
