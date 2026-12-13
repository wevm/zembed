# Driving a cell one stop at a time

Choose `start` instead of `run` when a worker must stop between calls. It returns a live cell synchronously. Inspect `cell.state` now and after every operation.

|Status|Next action|
|---|---|
|paused|Call `proceed()` for another slice or take a snapshot.|
|waiting|Read `pending`. Resolve or reject one outstanding operation, or take a snapshot.|
|done|Consume the final events and close the cell.|
|failed|Read `error.message` and the optional stack. Close the cell.|

`events` describes the new effects at this stop. `pending` describes work still outstanding at a wait. An older call can remain pending without appearing in the latest events.

A pause carries no report. Continue to the next wait before deciding that an earlier pending call disappeared. Always close manual cells, including on error.

> **Ownership**
>
> `close()` releases the cell. Repeated closes have no effect. `run()` handles cleanup automatically.
