# Heap capacity and resident memory under allocation churn

Two cells can reserve the same arena and touch different numbers of pages. A third may
touch nearly every page while keeping only one large buffer alive at a time. Lowering the
capacity can force earlier collection, but it can also reject a legitimate live set.

## Keep the admission limit separate from the collection threshold

A hard limit answers whether an allocation can ever fit. A threshold answers when another
walk over the heap might pay for itself. Tying the two together makes a larger safety margin
an instruction to retain more garbage.

For short-lived buffers, [earlier collection](../../007-garbage-collection/research/) can
reduce the peak without changing admission. For retained objects, repeated walks recover
little space. A smaller limit makes sense only when the host accepts the resulting refusals.

## Evidence

The [sweep at `780eaa2`](../../../../bench/heaps.md) used 45 workloads, eight limits and
eight runs per combination. At 16 MiB, 43 workloads completed. At 20 MiB all 45 completed.
This identifies the smallest successful limit in the sweep, not the minimum for other programs.

At both 20 and 64 MiB, median peak RSS was 17.25 MiB for rotating buffers and 9.70 MiB for
rotating objects. At 4 MiB the object workload used 5.58 MiB RSS but took 689.62 ms CPU,
against 135.97 ms at 64 MiB. RSS includes memory outside the arena.

Follow the [method](../../../../bench/METHOD.md#compare-heap-limits) and group the
[samples](../../../../bench/heaps.csv) by workload and limit. Check the outcome of every run
before comparing medians. Dropping exhausted runs selects for smaller workloads.
