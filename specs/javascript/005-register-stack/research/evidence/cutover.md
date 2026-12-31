# Register windows against the hybrid interpreter

The [hybrid control][base] already executed hot arithmetic in registers. The experiment
asked whether one window convention could replace the hybrid without a slowdown above 5%
on any measured cell workload. A comparison with a different engine cannot answer that question.

The same early build beat another engine on process workloads but missed the local
slowdown limit on a warm cell. The two comparisons answer different questions.

```text
                      Early register build
                               |
            +------------------+-------------------+
            |                                      |
      Against Ibex                        Against hybrid 25ec18d
      21 process workloads                warm cell, 100 pairs
            |                                      |
      21 wins out of 21                   100 us -> 108 us
            |                                      |
      Faster than Ibex                    ratio interval 1.067 to 1.103
                                                   |
                                          above 1.05: reject
```

## The early candidate exceeded the ceiling on two workloads

The [first comparison][early] alternated 100 pairs on Linux core 2. Warm cells took 100 µs
on the hybrid and 108 µs on the candidate. The 95% interval for the paired time ratio was
1.067–1.103. Strings took 19.182 and 20.574 ms, with an interval of 1.070–1.083.

Both lower bounds exceeded 1.05. Cold start and thaw also failed to exclude a loss above
5%. Yet this candidate beat Ibex `97a44c3` on all 21 process workloads. The two controls
would have suggested different decisions.

## Faster starts did not fix restore time

The intermediate builds expose two independent costs. Retaining pages helps the next cell
start. It does little for a reader that must establish every object boundary before it can
resume. In particular, a faster decoder can still lose if a second walk rereads the heap.

The development runs used the same hybrid control on core 2. The labels below identify
local builds, not release tags. Ratios above one mean slower execution. Each row describes
a whole build, so differences between rows cannot isolate a particular edit.

| Build | Pairs | Change under study | Remaining problem |
| --- | ---: | --- | --- |
| r10 | 21 | Retain 64 KiB on recycle | Warm ratio 1.010, strings 1.064. The run reused the r9 snapshot executable. |
| r15 | 21 | Check boundaries with a bitmap and decode differences in vectors | Restore ratio 1.151, warm 1.067. |
| r16 | 21 | Reuse buffers and populate pages in batches | Warm reached 0.990 but restore still took 1.126 times the control. |
| r18 | 100 | Check layout during reconstruction and index relevant cells | Restore and calls had upper bounds of 1.055 and 1.054. Neither cleared 1.05. |
| r19 | 100 | Copy wider LZ matches and cache captured boxes | Calls reached 0.931 and restore 0.968. Regular expressions and strings remained at 1.033 and 1.030. |

These are exploratory results from the December 12 cutover log. The pilot binaries and raw
pairs do not accompany the [final record][final]. Some pilots overlapped other builds.
Only the final comparison below supports the release decision.

## More validation could reject valid cells

One candidate accepted a malformed program with a fresh checksum. Another required the
logical length of a closure's captures to match its allocation. A valid closure can have
spare capacity. That check made simulation seed 1 fail to restore a valid cell.

The two errors need opposite controls. The [edited snapshot corpus](https://github.com/wevm/zembed/blob/v0.46.1/src/snapshot_fuzz.zig)
tests rejection. The [host exchange](../../../../../tests/migration/check.mjs) requires acceptance
and equal remaining fuel. A reader that rejects every unfamiliar record can pass rejection
tests while losing the ability to resume work.

## The final comparison included 500 pairs

The [final experiment][final] extended 100 pairs by 400 when the regular expression interval
crossed 1.05. The decoder combined delta expansion with layout checks. The collector could
discard dead locals. The candidate also changed execution paths, so the timings cannot isolate
the cost of register addressing.

| Workload | Hybrid median | Window median | Paired ratio, 95% interval |
| --- | ---: | ---: | ---: |
| Cold start | 1.174 ms | 1.163 ms | 0.979–0.997 |
| Warm cell | 102 µs | 100 µs | 0.980–0.990 |
| Nested call | 18.7 µs | 19.0 µs | 1.011–1.016 |
| Thaw | 5.092 ms | 4.979 ms | 0.968–0.985 |
| Loop | 40.197 ms | 40.216 ms | 1.000–1.002 |
| Calls | 8.420 ms | 7.841 ms | 0.926–0.932 |
| JSON | 32.323 ms | 32.157 ms | 0.990–0.997 |
| Regular expressions | 11.483 ms | 11.978 ms | 1.034–1.043 |
| Strings | 19.766 ms | 20.300 ms | 1.021–1.030 |
| Objects | 210.983 ms | 216.929 ms | 1.022–1.028 |
| Promises | 14.526 ms | 15.076 ms | 1.033–1.042 |

Each ratio divides the candidate time by its paired control time. Dividing column medians
does not recover the interval. These intervals describe individual workloads after the extra
rounds. They provide no simultaneous confidence guarantee across workloads.

## Reproduction and limits

Build `25ec18d` and `ec7fd12` separately with Zig 0.17.1 on Linux x86-64. Run each revision's
`zig build cell-metrics` on the same idle core. Alternate the order, check replies and keep
one ratio per pair. Compare cold starts separately from additional cells in a live process.

The original driver ran `taskset -c 2 node metrics.mjs`. The [record][final] preserves the
results, not the raw pairs or that driver. The repository runner supports a new comparison,
not exact reconstruction of the intervals. These measurements describe historical builds.

[base]: https://github.com/wevm/zembed/commit/25ec18d0da95142085bdeccdc72be7a29ca444ce
[early]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L66-L101
[final]: https://github.com/wevm/zembed/blob/ec7fd122461c86788c3b13908cf49962abe48c8f/DECISIONS.md#L5-L65
