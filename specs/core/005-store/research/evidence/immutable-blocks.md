# One changed page adds three immutable objects

**Keep immutable file data outside the head.** One byte changed in an 8 MiB file.
The prototype added 7,944 logical object bytes and a 132-byte head. A SQLite transaction
selected that head and recorded its witness. This is neither an on-disk format nor a disk traffic estimate.

## Count the changed path

Generate 131,072 lines. Each holds `A`, an eight-digit zero-padded index from zero, 54 `x`
bytes and a newline. Pin the [file tree](../../../003-files/research/evidence/copy-on-write.md). Replace
the first byte of the penultimate line with `B`.

Hash every payload with SHA-256. Encode index nodes with a four-byte header for version,
level and child count. After each 32-byte child digest, write cumulative byte and line counts
as two little-endian 32-bit integers. Rebuild page-local counters from the data.

| Object | Original count | New objects | New bytes |
| --- | ---: | ---: | ---: |
| Payload | 2,048 | 1 | 4,096 |
| Leaf with 32 children | 64 | 1 | 1,284 |
| Root with 64 children | 1 | 1 | 2,564 |

The head contains the root digest, revision and receipt. The counts exclude the witness,
keys, indexes, transaction log and old objects. Hashing both complete versions established
the delta. An incremental writer should hash only dirty paths.

## Verify every byte after reopening

Use a fresh copy of the initial database per cut. Write the three blocks through the
[SQLite adapter](../../dst/sqlite.ts), then compare and exchange the head. Kill the writer
at each point. Reopen, verify each digest and cumulative count, then compare all 8 MiB.

| Cut | Token | Visible bytes and evidence |
| --- | ---: | --- |
| After the page, leaf or root write | 1 | Original file, no edit receipt |
| Between the head update and witness insert | 1 | Original file, no edit receipt |
| After commit, before reply | 2 | Edited file, receipt and matching witness |

Retrying the winning bytes returned `replayed`. Different bytes at the old token returned
`conflict`. Publishing before staging produced `missing-block`. Zeroing the new page produced
`corrupt-block` while the old root still reconstructed the original.

The probe loads the complete file on restart. It does not measure lazy reads, garbage collection
or recovery after power loss. Repeat with directory changes and many retained versions before
selecting a persistent fanout or reclaiming old objects.
