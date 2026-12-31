# Reusing a compiled module when the session store changes

A program increments a stored counter. Every start uses the same source, but every write
changes the next input. Including the store in the cache key forces a miss on every start.
Ignoring the store while saving the initialized program repeats the first increment.

The cached part ends before the counter enters the program. Both starts use the same code.

```text
             compile once: code for counter = counter + 1
                                |
                     reusable module image
                        /              \
                       v                v
                  first start       second start
                       |                |
 current store:  7 --> read             read <---+
                       |                |        |
                       v                v        |
                     save 8           save 9     |
                       |                         |
                       +---- next input is 8 ----+

 Wrong boundary: cache after reading 7 -> save 8 -> save 8 again
```

## Stop preparation before the first read of session state

Capture the module before the prelude reads the store, room or tools. On each launch,
install the current context and run the remaining setup. The boundary determines both how
much work a hit saves and what can invalidate it.

Moving that boundary earlier can cost time when the context never changes. Even a hit
has to install the inputs again. Moving it later requires a new dependency for every value
that setup observes. The language remains a dependency because it changes how compilation
interprets the source itself.

## Evidence

The [Linux comparison][record] ran 30 interleaved release rounds with Nanocode `8c114a5`.
It subtracted one start's process CPU from 1,000 starts and divided by 999. Median CPU per
additional start fell from 100.17 to 24.62 µs with a changing counter. In separate runs,
tiny fixed-context cells rose from 18.04 to 22.30 µs.

The [earlier key][first] required identical context. Its fixed `Store 42` workload took
59.85 then 9.40 µs per additional cell. Repeating the same write kept that key useful.
Incrementing a counter deliberately invalidates it. The two studies used different workloads
and run lengths, so their endpoint timings do not form a series.

The later comparison implies a 75.55 µs saving on a changing start and a 4.26 µs penalty
on a fixed one. Under a simple additive model, one changing start offsets about 17 fixed
starts. This is a sensitivity calculation using medians, not an observed crossover.

An alternating pair of distinct modules can miss a one-entry cache every time, even with
constant inputs. Measure hit runs and switches separately before extending that estimate
to a session that interleaves scripts.

The [simulation](https://github.com/wevm/zembed/blob/v0.46.1/tests/sim/zembed.zig) changes the stored input from 1 to 9.
The expected result rises from 7632 to 7640. The [stale context mutation](https://github.com/wevm/zembed/blob/v0.46.1/specs/javascript/018-cells/dst/zembed_cell.mutations.json)
replaces input only on a hit. The [language control](../../../../tests/migration/typescript.mjs)
keeps the source fixed and expects `false`, `false`, `42`, `42`, `false` across five starts.
Neither comparison isolates preparation time from the surrounding process protocol.

[first]: https://github.com/wevm/zembed/commit/3a00777fc3663c44a676db3b4e1dc80e3f102385
[record]: https://github.com/wevm/zembed/commit/9c8c451a8a29f8a66e27820c207a3c42ac047c44
