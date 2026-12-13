# Reading output in order

`onEvent` reports effects as the driver receives them. The final `output` array contains only text and images. `stored` holds the resulting key/value map.

```js
// Listen to events in the order the cell emits them.
const pair = await runtime.run({
  tools: { double: n => Number(n) * 2 },
  onEvent: event => console.log(event.type),
  source: `
    const values = await Promise.all([
      tools.double(3), tools.double(7)
    ])
    text(values)
  `,
})
console.log(pair.output)
```

The host observes `tool`, `tool`, then `text`. The handlers can overlap. `Promise.all` preserves the input order in the result, so the single text item contains `[6,14]`.

|Event|Payload|
|---|---|
|text|`text` as a string. Objects and arrays use JSON when possible.|
|image|`dataUrl` and `detail`. Pass a data URL to `image()` in the cell.|
|store|The `key` and its JSON `value`.|
|tool|Call `id`, `name`, `input` and the optional `omitted` flag.|
|timer|Call `id` and `delayMs`.|
|timer-cleared|The cancelled timer’s call `id`.|
|yield|A request for the host to yield control.|

> **Output limits**
>
> The TypeScript driver allows 16 MiB of output per run and 256 pending calls. Each text or image payload counts at least one byte. A report also has a 16 MiB limit.
