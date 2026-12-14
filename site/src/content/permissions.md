# Sharing a narrower view

Let the owner reserve seats and quote prices. Give the comparison step only the lookup. A view borrows the machine and cannot close it or regain a removed tool.

```js
// Remove one tool for the view and the other for one run.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({
    tools: { price: () => 21, reserve: () => true },
  })],
})
const quotes = os.scope({ tools: ['price'] })
console.log(quotes.capabilities)
const result = await quotes.js.exec({
  source: 'text(await tools.price())',
  tools: [],
})
console.log(result)
```

The view reports `languages: ['js']` and `hostTools: ['price']`. The run fails with `permission-denied`. A later run on `quotes` can still call `price`.

Omit `tools`, `programs` or a limit to inherit it. Pass `programs: []` to disable JavaScript. The method still exists, but `exec` rejects before the guest starts. `quotes.scope({ tools: ['reserve'] })` throws `Os.HostError` with code `denied`.

> **Two policies**
>
> Scopes restrict program and tool names. Configure built-in [file and network access](#workspace) separately for owner cells and sessions.
