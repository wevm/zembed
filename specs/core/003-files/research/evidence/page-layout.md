# Four KiB trades little payload for fewer references

**A 4 KiB page came within 65,856 bytes of the smallest retained history with 12,790 fewer
references.** This experiment estimates the cost of immutable versions. It does not measure
RAM usage, compression or disk traffic.

```text
# Split each of 866 distinct blobs from byte zero, once per width.
offset  0                       4096                    8192
whole   [one digest for the entire blob ...                 ]
4 KiB   [        4096 B        ][        4096 B        ] ...
1 KiB   [1024][1024][1024][1024][1024][1024][1024][1024] ...

each piece, including the unpadded tail
  +-- SHA-256 new across history? -- yes --> add payload length
  +-- every occurrence ------------------> add 32 B for the reference

first tree: retain hashes, subtract both charges from the totals
```

## Count the bytes of distinct file versions

Walk the 53 first-parent commits through [db4d4e0][tip] in chronological order. The sample
includes every tracked blob, including binary inputs. It contains 866 distinct blobs.

1. Enumerate commits with `git rev-list --first-parent --reverse db4d4e0`.
2. Read each new blob ID once with `git ls-tree -r` and `git cat-file blob`.
3. Split each blob from offset zero at the chosen width. Keep the unpadded tail.
4. Count each SHA-256 payload once across history. Charge 32 bytes per occurrence in each distinct blob.
5. Subtract the first tree's payload and references. Keep its digests for later matches.

| Unit | New payload, bytes | References | Total, bytes |
| --- | ---: | ---: | ---: |
| Whole file | 17,482,534 | 654 | 17,503,462 |
| 1 KiB | 14,896,386 | 17,416 | 15,453,698 |
| 4 KiB | 15,371,522 | 4,626 | 15,519,554 |
| 16 KiB | 16,553,195 | 1,456 | 16,599,787 |
| 64 KiB | 17,285,926 | 780 | 17,310,886 |

An extra six bytes per reference would flip the 1 KiB and 4 KiB results. The
[snapshot experiment](copy-on-write.md) uses eight additional bytes for byte and line totals,
but also shares whole index nodes. This estimate counts neither effect.

## File history and edit locality answer different questions

Inserting one byte at the front shifts every aligned chunk. The [edit experiment](file-index.md)
instead keeps later pages in place. Repeat the history study with actual edit boundaries,
content-defined chunks and retained roots before choosing a persistent format.

[tip]: https://github.com/wevm/zembed/commit/db4d4e0e178db77e0958185eec975274787f7b3d
