# Moving between hosts

A native process and a WebAssembly instance can place a heap at different addresses. zembed stores references as offsets. A reference to byte 320 remains valid when the heap moves.

Keep the original library, compatible snapshot format and initial image available until all outstanding work finishes. A custom image also needs matching script bytes, order, base heap and contract. Change the contract ID when tool semantics change.

Transfer the raw bytes through the SDK, then supply the receiving host’s providers. Check the run identity, effective grants and journal position before restoring. Do not start the original script again if restore fails.

> **Migration**
>
> The [cross-host suite](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/tests/sdk/parity.ts) exercises transfers between TypeScript, Zig and Rust. The process protocol uses base64 for its transport.
