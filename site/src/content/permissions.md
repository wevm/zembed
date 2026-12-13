# Narrowing a runtime’s grants

Use separate policies for custom tools and built-in operations. Omitting a tool map inherits the runtime’s handlers. Passing an empty map removes them for that run.

```js
// Restrict this run to an empty tool map.
const restricted = await host.run({
  tools: {},
  source: `
    try { await tools.greet('Ada') }
    catch (err) { text(err.message) }
  `,
})
console.log(restricted.output)
```

The guest prints `Unknown tool: greet`. If the runtime sets a tool map, a run may keep a subset of the same handlers. Replacing one with a different function under the same name fails policy validation.

For built-ins, set `sandbox` when creating the runtime. An explicit per-run sandbox replaces inherited access grants within that ceiling. Set an empty runtime policy to prevent runs from adding access.

> **Metadata**
>
> `allTools` populates the guest’s `ALL_TOOLS` value. It describes tools. It does not register a handler or grant access.
