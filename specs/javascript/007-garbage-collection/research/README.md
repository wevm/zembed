# Collect before two large stores overlap

**Survival matters more than allocation rate.** A stream can replace a large typed array
on each iteration. Delaying collection until after the next allocation can force the collector
to move two large live stores together. A retained collection needs room to grow instead.

Collect before a large allocation can overlap the previous buffer. Let the heap grow faster
when more objects survive. A fixed small growth step saves space on streams but repeatedly
moves long-lived data. A fixed large step charges even the shortest streams for spare space.

Reuse a gap only when the collector can still walk the heap and a new array reads as zero.
Consider a larger free list if mixed-size buffers frequently miss that gap and movement
costs more than tracking the extra entries.

## Evidence

### Replacing objects and retaining them put different pressure on the heap

The [growth experiment][growth] used 48 alternating ReleaseSafe pairs against `6d47cdd`,
one CPU and a 64 MiB heap limit. Read child resource usage and check the output each time.

| Workload | Peak RSS before and after | CPU before and after | Output |
| --- | --- | --- | --- |
| [Pages](../../../../bench/pages.js) | 62.60 to 17.23 MiB | 137.69 to 119.82 ms | `2484192` |
| [Batches](../../../../bench/batches.js) | 18.74 to 9.68 MiB | 172.82 to 171.80 ms | `2069422400:156:item4999` |

Fixed growth cost 49% more CPU on a separate 100,000-row retention control. A smaller peak
on a stream cannot justify that cost on long-lived objects.

### Reuse must preserve zero initialization

The [reuse experiment][reuse] tracked one walkable gap before live buffers. For 64 constant
4 MiB stores, moved data fell from 64 to 4 MiB. A ramp fell from 137 to 91 MiB.
Splitting the high end instead hurt rotating sizes.

Across 12 alternating pairs the pages run took 36.99 then 33.81 ms warm CPU. Peak RSS rose
from 20,774 to 20,782 KiB. Do not combine these timings with the first experiment.

Run `zig build sim` for [rotatingHeap and bufferResume](../../../../tests/sim/zembed.zig#L140).
Skipping the zero fill exposed dirty bytes after resume. Any larger free list must keep
walks valid through collection and preserve the same zero-initialization guarantee.

[growth]: https://github.com/wevm/zembed/commit/53ed3611c8ae3ef164f9e5a9df11268e732e9807
[reuse]: https://github.com/wevm/zembed/commit/10f4ae63da10318c2bc5d60eccdc453458cf9b67
