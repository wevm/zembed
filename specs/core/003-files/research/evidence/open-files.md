# Neither a path nor frozen bytes identify an open file

**An open reader must follow in-place writes but ignore a replacement at the same name.**
The distinction survives a snapshot. A path-only provider and a private file can therefore
agree on every fresh open and disagree on the next byte of a resumed read.

```text
# The cursor stays at byte offset 2 across the change.
open -> [al|pha] -> read al -> change directly or after restore
                                  |
             +--------------------+--------------------+
             v                                         v
overwrite the original                       rename over or recreate
name -> [br|avo] <- open record              name -> [br|avo]
                                             old  -> [al|pha]

Reader policy             Overwrite          Replacement
Follow the open record    avo                pha
Reopen by name            avo                avo
Freeze original content   pha                pha
```

## Three changes separate the implementations

Write `alpha`, open the file and consume `al`. Change the file, drain the descriptor and
open the path again. Every fresh open returned `bravo`. The table shows the remaining bytes
from the original descriptor.

| Change | Linux | Private Node image | Path-based provider |
| --- | --- | --- | --- |
| Overwrite the same file | `avo` | `avo` | `avo` |
| Rename another file over it | `pha` | `pha` | `avo` |
| Unlink and recreate | `pha` | `pha` | `avo` |

The experiment used Node 26.13.1 on Linux and the Wasm [Node image at db4d4e0][image].
Repeat directly, then snapshot at a tool wait after the first read and mutate after restore.
For the provider, also mutate from a peer during the wait. Each schedule gave the same table.

Freezing the bytes fixes both replacement rows but breaks the overwrite row. The proposed
[file model](../../tla/Files.tla) uses separate names, inode IDs and open records. Its `freeze`
and `reopen` faults capture the two wrong implementations. A provider without stable IDs
cannot support this kind of handoff.

## Transferring a whole file also changes what fits

In the same provider, fill a 262,144-byte file with `A` and end it with `B`. Count base64
payload in both directions, excluding JSON framing. Clear the counter before each operation.

| Operation | Payload bytes |
| --- | ---: |
| Read size through `fstatSync` | 349,528 |
| Read the last byte | 349,528 |
| Replace the penultimate byte | 699,056 |

At 786,411 bytes the single-byte write failed. At 786,414 bytes even open failed. These
are observations of this bridge, not general file limits. A replacement provider should
measure metadata calls and ranges separately, with traffic proportional to the requested data.

[image]: https://github.com/wevm/zembed/blob/db4d4e0e178db77e0958185eec975274787f7b3d/src/lib/fs.js#L513-L535
