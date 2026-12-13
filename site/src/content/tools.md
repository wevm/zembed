# Calling a host tool

Give the runtime a map of names to functions. A script calls a function through `tools` and awaits the reply. The host receives a JSON value and can return a JSON value or a promise for one.

```js
// Expose a single operation to the script.
const host = await Runtime.create({
  tools: {
    greet: name => `Hello, ${name}!`,
  },
})
const greeting = await host.run({
  source: `text(await tools.greet('Ada'))`,
})
console.log(greeting.output)
```

The script produces the same greeting as the first example. This time the host decides how to format the name. In an application, validate the input in the handler before it acts on the request.

A handler also receives a second argument with the call `id` and an abort `signal`. A thrown error rejects the guest promise with `Tool failed`. The guest does not receive the original exception.

> **Two runtimes**
>
> `host` exposes `greet`. The first `runtime` has no registered tools. The examples below keep these names distinct.
