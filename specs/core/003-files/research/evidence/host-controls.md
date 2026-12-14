# An open handle changes the comparison

**Compare path calls with path calls.** A held descriptor can reuse both lookup state and
allocation capacity. A borrowed view also avoids work that an independent result must perform.
Neither is a substitute for an owned read through a fresh path lookup.

```text
# Node-style range reads from the same 8 MiB memory file.
path   | open -> read(offset, 64 KiB) -> close | repeat per range
held   open -> | read(offset, 64 KiB) | repeat -> close

Ownership check                    Offset check
read -> writable array             varying file bytes
        | mutate one result          |              |
        v                            v              v
read again -> original bytes       read(offset) == reference slice
                                   read(0)      != distinct slice
```

## Read a range and then mutate it

Use the [packed experiment's](copy-costs.md) three-process schedule on Node 26.13.1.
Read 64 KiB from an 8 MiB memory file. Each path read returns a new writable array. For
Node-style APIs, open, read at an explicit offset and close. Keep the handle for the control.

| Implementation | Path read, µs | Held read, µs | Path replacement, µs |
| --- | ---: | ---: | ---: |
| Original flat experiment | 16.046 | No handle | 75.493 |
| Packed experiment | 10.033 | No handle | 7.124 |
| [Node experimental VFS][node] | 12.216 | 10.324 | 10.508 |
| [memfs 4.80.1][memfs] | 15.408 | 13.905 | 11.968 |
| [ZenFS 3.0.0][zen] | 102.618 | No sample | 130.309 |

Replacement uses a 64 KiB file. All backends replace existing bytes, but their metadata,
permissions and promise work differ. None of these comparisons substitutes a positional
write for a guarded text edit. The Bun held memfs read took 9.009 µs against 9.688 µs for
the packed path. There is no uniform ranking.

Change one result and read again. Also seed varying bytes and compare every distinct range
with a reference slice. Repeating one line alone let an incorrect offset look correct.
Forcing offset zero failed the varying-input control.

## Append measures spare capacity

Append 64 bytes 128 times per batch to an 8 MiB file. Node VFS took 5,380 µs per path
append and 0.773 µs per held append. The [path helper][append] opens again. The
[memory provider][memory] passes the used prefix. A [held handle][write] retains spare capacity.

The [WASI shim][wasi] grows to the requested length. Repeated growth copies the prefix.
The [TypeScript compiler filesystem][ts] instead returns strings. Neither a synchronous
descriptor nor slicing an ASCII string provides the same contract as the asynchronous path.

Keep capacity with a private file across opens. Check the entire result after mutating
the original input buffers. Dropping one byte per append produced 66,544 bytes instead of
66,560 in a short control. Measure first allocation separately from repeated growth.

[node]: https://github.com/nodejs/node/blob/e9c277643b0249c50f6e6de5413be8a88ea11b6a/doc/api/vfs.md#L13-L70
[append]: https://github.com/nodejs/node/blob/e9c277643b0249c50f6e6de5413be8a88ea11b6a/lib/internal/vfs/provider.js#L332-L362
[memory]: https://github.com/nodejs/node/blob/e9c277643b0249c50f6e6de5413be8a88ea11b6a/lib/internal/vfs/providers/memory.js#L503-L509
[write]: https://github.com/nodejs/node/blob/e9c277643b0249c50f6e6de5413be8a88ea11b6a/lib/internal/vfs/file_handle.js#L526-L613
[memfs]: https://github.com/streamich/memfs/blob/2a74f83e90b870fe8ded86b37907c20950cd7090/packages/fs-core/src/Node.ts#L196-L239
[zen]: https://github.com/zen-fs/core/blob/60c18d2d0ed0c34c4324addf6d9035c22f25f74e/src/backends/memory.ts#L15-L80
[wasi]: https://github.com/bjorn3/browser_wasi_shim/blob/4a55f2a519d0ddfa7e4609c42e0c9769c37c9ae8/src/fs_mem.ts#L54-L104
[ts]: https://github.com/microsoft/typescript-go/blob/2bd066d87f5bafd315be9f40889d0a60b9e58e0b/_packages/native-preview/src/api/fs.ts#L146-L151
