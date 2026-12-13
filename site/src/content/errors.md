# Diagnosing a failed run

First check whether the SDK returned a result or threw. A guest exception returns `failed` with an error and any earlier output. A host operation can throw `Errors.HostError`. Use its `code` rather than matching prose.

```js
// Inspect a guest exception without losing output.
const failure = await runtime.run({
  source: `text('before'); throw Error('bad input')`,
})
if (failure.status === 'failed')
  console.log(failure.output, failure.error.message)
```

The output still contains `before`. The failure message is `Error: bad input`. A rejected host promise from cancellation instead carries the abort reason.

|Host error code|What to check|
|---|---|
|`closed`|The application used a cell after cleanup.|
|`not-paused`|Only call `proceed` after a pause.|
|`unknown-call`|Use a current pending ID. Do not answer a settled or cleared call.|
|`invalid-snapshot`|Check the bytes, image, memory ceiling and phase.|
|`invalid-policy`|Check library selection, grant scopes and inherited limits.|
|`invalid-limit`|Check that the numeric limit fits the accepted range.|
|`unsupported-language`|Select a runtime with the TypeScript parser.|
|`invalid-json`|Check values at the host boundary for JSON compatibility.|
|`out-of-memory`|Reduce live data or increase the permitted heap.|
|`report-limit`|Reduce the amount emitted between stops.|
|`timer-limit`|Check timer delays and outstanding timers.|
|`invalid-report`|Check the bridge and wasm module versions.|

If a run reports `The cell waits without a pending call.`, the promise has no external work left to settle it. Check that a tool, timer or queued job can actually resolve it.

> **Diagnostics**
>
> Use `error.stack` when present. The guest cannot inspect the original exception thrown inside a host handler. [Host errors](https://github.com/wevm/zembed/tree/db4d4e0e178db77e0958185eec975274787f7b3d/bindings/ts/src/Errors.ts)
