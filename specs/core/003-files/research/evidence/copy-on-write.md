# A shared ancestor makes a page shared

**Checking a page's own reference count is insufficient.** Two snapshots can point at one
root that owns one leaf that owns one page. Only the root count changes when the second
snapshot pins the file.

```text
# Pin the 8 MiB file, then edit one byte in the penultimate line.
before    pin --+
                +--> root (2 refs) --> last leaf (1) --> last page (1)
          file -+

after     pin -----> old root --> old last leaf --> old last page
                        |               |
                    63 shared       31 shared
                    leaves          pages in this leaf pair
                        |               |
          file ----> new root --> new last leaf --> edited last page
                     1,704 B    + 520 B          + 4,164 B = 6,388 B
```

## Count the first write after a pin

The Zig prototype copied a file value and incremented one root count. It checked exclusive
ownership at every level before changing any payload or extending the last page in place.
It staged replacements before changing a visible reference.

| Object on x86-64 | Capacity in bytes | Contents |
| --- | ---: | --- |
| File | 16 | Root pointer and UTF-8 tail state |
| Root | 40 plus 16 per reserved link | Leaf pointers and cumulative totals |
| Leaf | 520 | Two 32-bit fields and 32 local page entries |
| Page | 4,164 | 4,096 data bytes, 64 index bytes and a reference count |

Fill an 8 MiB file with 64-byte lines. Pin it and change one byte in the penultimate line.
Compare addresses at both levels. The versions shared 2,047 of 2,048 pages and 63 of 64 leaves.
The new root reserved 104 links.

The new capacity was 40 + 104 × 16 + 520 + 4,164 = 6,388 bytes before allocator overhead.
The [persistent representation](../../../005-store/research/evidence/immutable-blocks.md) has different costs.

## Test the writer in both directions

Keep the original pin and edit each of the 2,048 pages in turn. Require one extra live page
per first edit. Extend a pinned partial tail and repeat with the two versions exchanging roles.
The old bytes stayed intact in all three prototype checks.

The prototype covers a file, not a workspace fork. A fork must also retain the directory and
inode maps and account for open files. Revisit the layout after measuring repeated split and
merge cycles. The two-level prototype lacks general rebalancing.
