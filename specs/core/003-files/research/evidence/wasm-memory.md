# An 8 MiB file can occupy 48.625 MiB of Wasm capacity

**Bound both directions of transfer.** Replacing the page index alone barely changed the
high-water mark. The input buffer, resident pages and read buffer can all coexist.

## Measure capacity at each boundary

The experiment used Node 26.13.1, Zig 0.17.1 and two private volume prototypes. Start a fresh
instance per column. Sample `memory.buffer.byteLength` after each step. The values below are
MiB of linear address space. They exclude JavaScript buffers and say nothing about RSS.

| Step | Flat, whole input | Flat, 64 KiB input | Tree, whole input |
| --- | ---: | ---: | ---: |
| Open | 0.25 | 0.25 | 0.25 |
| Reserve input plus paths and grants | 16.25 | 0.375 | 16.25 |
| Populate 8 MiB | 32.5 | 16.875 | 32.6875 |
| Read all bytes in 64 KiB ranges | 32.625 | 17 | 32.8125 |
| Also request the entire file at once | 48.625 | 33 | 48.8125 |

Zig's [Wasm allocator][allocator] uses size classes. An input just over 8 MiB can require
a 16 MiB allocation. Releasing the volume did not shrink the linear memory of that instance.

Read every 4 KiB page separately and compare addresses. All 2,048 addresses differed.
The common flat stride was 4,160 bytes. Even adjacent allocations separated payloads with
metadata, forcing a gather before a large copy to JavaScript.

## Preserve one publication across many chunks

The 17 MiB run seeded the first chunk, appended the rest and compared the assembled ranges
against all original bytes. Each write committed separately. It cannot substitute for one
atomic replacement, and the final whole read still raised capacity to 33 MiB.

For an atomic transfer, reserve the destination privately, validate across chunk boundaries
and publish once. Read from a single pinned version. Reject an optimization if a mid-transfer
failure changes visible bytes or advances the revision. Measure peak capacity with both versions live.

[allocator]: https://codeberg.org/ziglang/zig/src/tag/0.17.1/lib/std/heap/BrkAllocator.zig
