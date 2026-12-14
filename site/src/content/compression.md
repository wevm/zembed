# How snapshot size grows

The encoder groups allocations by layout. For each group, it records differences from the preceding allocation with the same header.

LZ77 compresses repeated patterns in that stream. Snapshot size depends on how often those differences repeat. Measure the byte length of a real snapshot before sizing a store.

**Example: repeated differences.** The IDs `1000, 1001, 1002` produce a base value of `1000` and two identical increments of `1`.

> **Further reading**
>
> [Shape-delta compression](https://github.com/wevm/zembed/tree/f602298/specs/javascript/016-shape-delta-compression) and [restore validation](https://github.com/wevm/zembed/tree/f602298/specs/javascript/030-restore-validation) describe the format and its checks.
