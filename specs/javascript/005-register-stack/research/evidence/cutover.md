# Register windows against the hybrid interpreter

The [hybrid control][base] already executed hot arithmetic in registers. The experiment
asked whether one window convention could replace the hybrid without a slowdown above 5%
on any measured cell workload. A comparison with a different engine cannot answer that question.

## The early candidate exceeded the ceiling on two workloads

The [first comparison][early] alternated 100 pairs on Linux core 2. Warm cells took 100 µs
on the hybrid and 108 µs on the candidate. The 95% interval for the paired time ratio was
1.067–1.103. Strings took 19.182 and 20.574 ms, with an interval of 1.070–1.083.

Both lower bounds exceeded 1.05. Cold start and thaw also failed to exclude a loss above
5%. Yet this candidate beat Ibex `97a44c3` on all 21 process workloads. The two controls
would have suggested different decisions.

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
