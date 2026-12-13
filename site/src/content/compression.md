# How snapshot size grows

The encoder groups allocations by layout. For each group, it records differences from the preceding allocation with the same header. A sequence of IDs such as 1000, 1001 and 1002 becomes a base value and two increments of one.

LZ77 compresses repeated patterns in that stream. A thousand unique values can therefore compress well if their differences repeat. Measure the byte length of a real snapshot before sizing a store.

> **Further reading**
>
> [Shape-delta compression](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/specs/016-shape-delta-compression) and [restore validation](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/specs/030-restore-validation) describe the format and its checks.
