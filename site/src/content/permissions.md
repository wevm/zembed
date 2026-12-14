# Sharing a narrower view

The owner can read the build log and clear it. Give the agent a view that can only read. A view borrows the machine and cannot close it or regain a removed tool.

```js
// Remove one tool for the view and the other for one run.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const lines = ['a.ts: error']
await using os = await Os.create({
  programs: [javascript({
    tools: { read: () => lines, clear: () => lines.splice(0) },
  })],
})
const reader = os.scope({ tools: ['read'] })
console.log(reader.capabilities)
const result = await reader.js.exec({
  source: 'text(await tools.read())',
  tools: [],
})
console.log(result)
```

The view reports `languages: ['js']` and `hostTools: ['read']`. The run fails with `permission-denied` because `tools: []` removes the last tool for this run. A later run on `reader` can still call `read`.

Omit `tools`, `programs` or a limit to inherit it. Pass `programs: []` to disable JavaScript. The method still exists, but `exec` rejects before the guest starts. `reader.scope({ tools: ['clear'] })` throws `Os.HostError` with code `denied`.

> **Two policies**
>
> Scopes restrict program and tool names. Configure built-in [file and network access](#workspace) separately for owner cells and sessions.
