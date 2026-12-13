# Running a cell

Create a runtime once. Each call to `run` creates an independent cell, drives it to completion and releases it. A later call starts with fresh JavaScript globals.

```js
// Run a cell and read its first output.
import { Runtime } from 'zembed'

const runtime = await Runtime.create()
const result = await runtime.run({
  source: `text('Hello, Ada!')`,
})
console.log(result.status, result.output)
```

The host receives `done` and one text item. The string in `text()` crosses the boundary. A return value from an ordinary JavaScript function stays inside the cell.

Read `status` before treating the run as successful. A script can emit output and then fail.

> **Expected output**
>
> `done` and a text item with the value `Hello, Ada!`. Use [manual execution](#states) if the application must save work before completion.
