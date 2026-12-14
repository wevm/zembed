# Warm execution and peak memory need different processes

**Reuse a reactor to time calls. Start a fresh process to attribute peak memory.** Node
startup can dominate a short Wasm call. A shared process remembers its largest allocation
even when a later workload releases all its memory.

Suppose a large workload peaks at 80 MiB and a small one at 12 MiB. The operating system
reports the highest value since process start, even after memory returns to the host.

```text
 Reuse for timing                 Isolate for peak memory

 start -> warm up                 start A             start B
             |                       |                   |
          run A  peak 80          run A               run B
             |                       |                   |
          run B  peak 80          exit A              exit B
             |                       |                   |
          exit                    80 MiB              12 MiB

 A hid B's smaller peak.          Each peak belongs to one workload.
```

Use the [benchmark method](../../../../../bench/METHOD.md) for matched inputs and independent
output checks. Pair candidate and baseline by workload, target and round on the same CPU.
Keep workload results separate. One slow case can disappear in an aggregate percentile.

## Plant a slowdown before selecting a metric

The [execution experiment][execution] tripled schema work. Native time rose from 7.9 to
113.8 ms and Wasm time from 153 to 424 ms in eight pairs. Adding a 4,099-byte custom
section tripped both raw Wasm size checks. Transport compression answers a separate question.

The [isolation experiment][memory] paired 44 workloads across native and Wasm wall time
and peak RSS. Adding a delay and allocation to snapshot writing tripped all four series
over eight pairs. A clean control passed and a missing pair failed.

These are sensitivity checks, not current timings. Keep an isolated row when a warm call
improves at the cost of a larger initial heap. Compare high-water capacity and resident
bytes separately, as in the [filesystem experiment](../../../../core/003-files/research/evidence/wasm-memory.md).

[execution]: https://github.com/wevm/zembed/commit/31978f012149f1441045133c4d6b0450e8d78b52
[memory]: https://github.com/wevm/zembed/commit/338a687f168719e74f5b7a649e286ba9b139bd2e
