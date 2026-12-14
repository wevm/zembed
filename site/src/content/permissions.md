# Sharing a narrower view

`os.scope` returns a view with a subset of the owner’s permissions. A view cannot close the machine or regain a removed tool. A single run can narrow the view further without changing later runs.

Omit `tools`, `programs` or a limit to inherit it. Pass an empty list to remove all names in that category. Disabling JavaScript leaves `exec` in place, but the method rejects before execution.

**Example: read-only access.** The owner can read and clear a build log. The view keeps only `read`. One run drops that tool too.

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

Calling `reader.scope({ tools: ['clear'] })` throws `Os.HostError` with code `denied`.

> **Two policies**
>
> Scopes restrict program and tool names. Configure built-in [file and network access](#workspace) separately for owner cells and sessions.
