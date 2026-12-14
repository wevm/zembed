# Reading output in order

Pass `onEvent` to `session.exec` to observe effects before the driver dispatches calls. The final `output` array contains only text and images. `stored` contains this turn’s writes.

|Event|Payload|
|---|---|
|text|`text` as a string. Objects and arrays use JSON when possible.|
|image|`dataUrl` and `detail`. Pass a data URL to `image()` in the cell.|
|store|The `key` and its JSON `value`.|
|tool|Call `id`, `name`, `input` and the optional `omitted` flag.|
|timer|Call `id` and `delayMs`.|
|timer-cleared|The cancelled timer’s call `id`.|
|yield|A request for the host to yield control.|

**Example: observe two concurrent calls.**

```js
// Listen to events in the order the cell emits them.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ tools: { double: n => Number(n) * 2 } })],
})
const session = os.js.session.create()
try {
  const pair = await session.exec({
    onEvent: event => console.log(event.type),
    source: `text(await Promise.all([
      tools.double(3), tools.double(7)
    ]))`,
  })
  console.log(pair.output)
} finally {
  session.close()
}
```

The host observes `tool`, `tool`, then `text`. The handlers can overlap. `Promise.all` preserves the input order in the result, so the single text item contains `[6,14]`.

> **Output limits**
>
> The TypeScript driver allows 16 MiB of output per run and 256 pending calls. Each text or image payload counts at least one byte. A report also has a 16 MiB limit.
