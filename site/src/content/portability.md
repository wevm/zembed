# Moving between hosts

zembed stores references as offsets from the base of the heap. This keeps references valid across native and WebAssembly hosts with different heap addresses.

Keep the original library, compatible snapshot format and initial image available until all outstanding work finishes. A custom image also needs matching script bytes, order, base heap and contract. Change the contract ID when tool semantics change.

Transfer the raw bytes through the SDK, then supply the receiving host’s providers. Check the run identity, effective grants and journal position before restoring. Do not start the original script again if restore fails.

> **Migration**
>
> The [cross-host suite](https://github.com/wevm/zembed/tree/f602298/tests/sdk/parity.ts) exercises transfers between TypeScript, Zig and Rust. The process protocol uses base64 for its transport.
