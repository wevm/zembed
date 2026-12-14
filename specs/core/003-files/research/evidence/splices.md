# A prepend need not change every later digest

An overwrite preserves offsets. A prepend moves every following byte. Compare absolute
page boundaries with a local split on the same input before choosing a durable file map.

```text
Prepend ! to 2,048 pages                 New objects   New logical bytes
  recut at every 4,096 bytes        ->         2,115           8,473,433
  split page 0 into 4,096 + 1       ->             5               8,029
    first leaf: 33 children -> 16 + 17
    remaining 63 leaves: same digests, one byte later
```

Use the [8 MiB fixture and SHA-256 encoding](../../../005-store/research/evidence/immutable-blocks.md).
Prepend `!` to the first page. Rebuild one version from fixed offsets and another with the
split above. Use parent-relative cumulative byte and newline counts for both.

Hash the index and payload objects. Count distinct digests absent from the original tree.
Reconstruct each version, check every digest and count, and compare against the prefixed flat
buffer. Both yielded 8,388,609 bytes and 131,072 lines.

The local version adds 4,097 payload bytes, 1,328 bytes in two leaves and a 2,604-byte root.
The control adds 2,049 payloads, 65 leaves and a root. Both allow 65 root children.

This Node 26.13.1 probe excludes directory, inode, head and database overhead. It does not
bound repeated growth or fragmentation. Test short neighbors, full roots and mid-file
insertions before fixing the fanout. The [transfer study](../../../005-store/research/evidence/publication.md)
varies physical grouping separately.
