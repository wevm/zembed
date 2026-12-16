# Direct writes save 16 MiB of Wasm capacity on an 8 MiB file

**Bound both directions of transfer.** The private filesystem can populate reserved pages
directly from a host buffer. A whole-file read still needs scratch space for disjoint runs.

```text
8 MiB input         Reserve path    Create file    Read whole file
                    and input       (43 runs)      into scratch

Stage in Wasm ----> 16.25 MiB ----> 27.125 MiB --> 43.125 MiB
Fill runs -------->  0.25 MiB ----> 11.125 MiB --> 27.125 MiB
```

## Packed pages need no whole-file input buffer

Compare two builds of the [bridge](https://github.com/wevm/zembed/blob/9982db7f3c859ed4aaeee5db66c091e175e683f6/src/files/bridge.zig) on Node 26.13.1.
Use a fresh instance per row and sample `memory.buffer.byteLength` in MiB after each
step. Both start at 0.25 MiB. This measures linear memory capacity. It excludes JavaScript
buffers and RSS.

Call `zfs_open`, then `zfs_input` with `/work/log` and, for the staged build, the payload.
Use 64-byte lines of 63 `x` bytes and LF. Point the working directory and both grant lists
at the `/work` prefix.

Call `zfs_call` with `put`. For direct input, pass address zero and the full length.
Check that `zfs.copy` requests successive source offsets and fills exactly 8,388,608 bytes.
The 2,048 pages took 43 calls, with up to 48 pages per run. Compare every byte on readback.

The host must also drop the instance on close. In Node, an import that captured exports
directly retained five memories across five closed machines. Access through the owner
retained none. The [packed SDK check](../../../../../tests/sdk/os.ts) counts memories via
`v8.queryObjects` while the host retains a closed machine and a scoped reader.

## Earlier prototypes separated the cost of the index

The experiment used Node 26.13.1, Zig 0.17.1 and two private volume prototypes. Start a fresh
instance per row. Sample the same capacity in MiB after each step.

```text
# Each row starts with a fresh 0.25 MiB instance. Values are MiB.
                  reserve     fill 8 MiB    range reads    whole read
flat, 8 MiB       16.25 ----> 32.5 -------> 32.625 ------> 48.625
tree, 8 MiB       16.25 ----> 32.6875 ----> 32.8125 -----> 48.8125
flat, 64 KiB       0.375 ---> 16.875 -----> 17 ----------> 33
                              ^             ^              ^
chunked input: seed + 127 appends           128 x 64 KiB   1 x 8 MiB
```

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
