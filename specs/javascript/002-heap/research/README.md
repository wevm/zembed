# Heap capacity and resident memory under allocation churn

Two cells can reserve the same arena and touch different numbers of pages. A third may
touch nearly every page while keeping only one large buffer alive at a time. Lowering the
capacity can force earlier collection, but it can also reject a legitimate live set.

## Keep the admission limit separate from the collection threshold

A hard limit answers whether an allocation can ever fit. A threshold answers when another
walk over the heap might pay for itself. Tying the two together makes a larger safety margin
an instruction to retain more garbage.

Each square represents 1 MiB below the ordinary limit, excluding the
emergency reserve. Both policies face the same 3 MiB request.

```text
                      0           4           8 MiB
                      |           |           |
Before collection     [L][L][D][D][D][ ][ ][ ]
                      L = live, D = dead, blank = free

Collect at 5 MiB      [L][L][ ][ ][ ][ ][ ][ ]
Keep 8 MiB limit      [L][L][N][N][N][ ][ ][ ]  new cells fit

Wrong: cap at 4 MiB   [L][L][ ][ ]
                            [N][N][N]           1 MiB over the limit
```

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

### Fewer page faults did not imply less CPU work

The predecessor's JSON workload incurred 4,380 faults. A profile attributed about 10% of
the run to fault handling. Two experiments targeted those faults by different means:
touch fewer pages by collecting young objects, or ask the kernel for several pages together.

| JSON experiment | Faults | Time |
| --- | ---: | ---: |
| Original allocation | 4,380 | 50.1 ms |
| Collect young objects and scan the old region | 2,019 | 56.1 ms |
| Populate in 256 KiB batches | 374 | 46.5 ms |

The nursery scanned old objects for references into young storage instead of tracking writes.
That scan alone consumed about 10% of the run. The workload fit without collection, so the
new collector competed against no tracing at all. The result does not rule out a write barrier.

Starting population at the realm boundary added 0.5 ms to startup and 217 KB to idle RSS.
Waiting for 1 MiB of growth avoided that initial cost. A 1 MiB batch tied 256 KiB while
committing more unused space at the frontier.

The Zjs record (`c4c08d96`, `DECISIONS.md`, lines 70–81) reports the best of 15 interleaved
runs for batched allocation, not a median. It gives no sample count for the nursery.
The current [native heap](https://github.com/wevm/zembed/blob/v0.46.1/src/heap.zig#L309) uses 64 KiB granularity. The historical
comparison does not rank that setting against 256 KiB.
