# Reusing a compiled module when the session store changes

A program increments a stored counter. Every start uses the same source, but every write
changes the next input. Including the store in the cache key forces a miss on every start.
Ignoring the store while saving the initialized program repeats the first increment.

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

The [simulation](../../../../tests/sim/zembed.zig) changes the stored input from 1 to 9.
The expected result rises from 7632 to 7640. The [stale context mutation](../../018-cells/dst/zembed_cell.mutations.json)
replaces input only on a hit. The [language control](../../../../tests/migration/typescript.mjs)
keeps the source fixed and expects `false`, `false`, `42`, `42`, `false` across five starts.
Neither comparison isolates preparation time from the surrounding process protocol.

[record]: https://github.com/wevm/zembed/commit/9c8c451a8a29f8a66e27820c207a3c42ac047c44
