# Heap growth for transient buffers and long-lived objects

A loop that replaces a large typed array and a loop that retains every array can allocate
at the same rate. In the first loop, a collection can reclaim old buffers. In the second,
each collection moves survivors without freeing much space.

The same 6 MiB buffer request triggers another collection only in the
streaming loop, assuming enough room under the hard limit.

```text
Before collection: 10 MiB above the pinned region (one block = 1 MiB)

                    Stream                   Retain
                    [####......]             [#########.]  # live, . dead
                         |                        |
Compact survivors        v                        v
                    [####]                   [#########]
Growth allowance    4 + 4/4 = 5 MiB          4 * 9 = 36 MiB
Next threshold      4 + 5   = 9 MiB          9 + 36 = 45 MiB
                         |                        |
Request 6 MiB       4 + 6 > 9                9 + 6 <= 45
                         |                        |
                         v                        v
                    Collect, then retry      Allocate directly
```

For a stream, collecting before the next large allocation can prevent two buffers from
overlapping in memory. For retained data, a larger growth allowance delays the next costly
collection. The collector uses the bytes it reclaimed to choose between these policies.

Reuse a gap only when the collector can still walk the heap and a new array reads as zero.
Consider a larger free list if mixed-size buffers frequently miss that gap and movement
costs more than tracking the extra entries.

## Evidence

### A fixed growth step cost 49% more CPU on the retention control

The [growth experiment][growth] used 48 alternating ReleaseSafe pairs against `6d47cdd`,
one CPU and a 64 MiB heap limit. Read child resource usage and check the output each time.

| Workload | Peak RSS before and after | CPU before and after | Output |
| --- | --- | --- | --- |
| [Pages](../../../../bench/pages.js) | 62.60 to 17.23 MiB | 137.69 to 119.82 ms | `2484192` |
| [Batches](../../../../bench/batches.js) | 18.74 to 9.68 MiB | 172.82 to 171.80 ms | `2069422400:156:item4999` |

Fixed growth cost 49% more CPU on a separate 100,000-row retention control. A smaller peak
on a stream cannot justify that cost on long-lived objects.

### The order of buffer sizes reversed the result

One pilot excluded large stores from the growth calculation. Across 12 rotated runs, RSS
fell from 62.49 to 23.09 MiB but CPU rose from 110.82 to 138.64 ms. A lower peak alone
would have selected the slower policy.

A second pilot delayed collection until usage exceeded 1.25 times the capacity term plus
the growth window. Six pairs per pattern on Linux x86-64 gave the following CPU changes.

| Sequence | Change relative to the pilot control |
| --- | ---: |
| Increasing sizes | −6.35% |
| Decreasing sizes | +28.82% |
| Fixed sizes | +85.34% |
| Mixed small sizes | +41.04% |

Waiting only until usage reached the capacity term still cost 21.20% on mixed small sizes.
These development runs preceded the [gap experiment][reuse]. The pilot log lacks the raw
pairs. The signs motivate testing several orders, not a precise estimate for another machine.

When sizes increase, a gap that held the last buffer may never fit the next one. Fixed sizes
can reuse exactly that space. Count moved bytes alongside CPU to distinguish that mechanism
from the cost of clearing new storage.

### Reuse must preserve zero initialization

The [reuse experiment][reuse] tracked one walkable gap before live buffers. For 64 constant
4 MiB stores, moved data fell from 64 to 4 MiB. A ramp fell from 137 to 91 MiB.
Splitting the high end instead hurt rotating sizes.

Across 12 alternating pairs the pages run took 36.99 then 33.81 ms warm CPU. Peak RSS rose
from 20,774 to 20,782 KiB. Do not combine these timings with the first experiment.

Run `zig build sim` for [rotatingHeap and bufferResume](https://github.com/wevm/zembed/blob/v0.46.1/tests/sim/zembed.zig#L140).
Skipping the zero fill exposed dirty bytes after resume. Any larger free list must keep
walks valid through collection and preserve the same zero-initialization guarantee.

[growth]: https://github.com/wevm/zembed/commit/53ed3611c8ae3ef164f9e5a9df11268e732e9807
[reuse]: https://github.com/wevm/zembed/commit/10f4ae63da10318c2bc5d60eccdc453458cf9b67
