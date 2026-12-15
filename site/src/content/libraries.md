# Libraries

Choose the smallest library that covers the script when registering JavaScript. A library supplies APIs. Host grants determine which external resources those APIs may reach.

|Library|What the cell can use|
|---|---|
|`esnext`|The default JavaScript environment and cell globals.|
|`web`|The default environment plus Web APIs such as `TextEncoder`.|
|`node`|The Web environment plus a subset of Node modules and a synthetic process environment.|
|`esnext.intl`, `esnext.temporal`|`Intl` and `Temporal` added to any library above. Both names select one image.|

**Example: encode text without network access.**

```js
// Select the Web library without network grants.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['web'] })],
})
const encoded = await sandbox.js.exec(`text(new TextEncoder().encode('A')[0])`)
console.log(encoded.output)
```

```zig
// Build the SDK with -Dlib=web.
var encoded = try sandbox.js.exec("text(new TextEncoder().encode('A')[0])", .{});
defer encoded.deinit();
std.debug.print("{s}\n", .{encoded.output[0].text});
```

```rust
// Enable the web feature on the zembed dependency.
let encoded = sandbox.js.exec("text(new TextEncoder().encode('A')[0])").await?;
assert_eq!(encoded.output, [zembed::Output::Text("65".into())]);
```

The example prints `65`, the first byte of the UTF-8 encoding of `A`. The same guest code can run in a Node image. Do not assume every Node package or platform API exists there.

**Example: format a date with Intl and Temporal.**

```js
// Add Intl and Temporal to the Node library.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node', 'esnext.intl'] })],
})
const result = await sandbox.js.exec(`
  const day = Temporal.PlainDate.from('2026-12-31').add({ days: 1 }).toString()
  text(new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', dateStyle: 'long' }).format(0) + ' ' + day)
`)
console.log(result.output)
```

```zig
// Build the SDK with -Dlib=node -Dintl=true. Create fails with error.Unsupported otherwise.
var sandbox = try sdk.Sandbox.create(gpa, io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{ .node, .@"esnext.intl" } })},
});
```

```rust
// Enable the node and intl features. Creation fails with HostError::Unsupported otherwise.
let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
    lib: vec![sandbox::Library::Node, sandbox::Library::EsnextIntl],
    ..Default::default()
})?;
```

The example prints `January 1, 1970 2027-01-01`. The FormatJS data covers English display names and the locales `src/lib/intl/build.mjs` lists.

**The Intl image costs only the sandboxes that request it.** Its realm holds 50 MiB of heap, so each cell needs a `memoryBytes` limit above that. The TypeScript host fetches the 7 MB module when a sandbox names the library. A sandbox spent 30 ms in `Sandbox.create`, 89 ms on its first run and 2.4 ms on each later fresh run, against 0.4 ms for `node` alone. Native builds link one image, so `-Dintl` grows the stripped cell from 2.3 MB to 58 MB.

**English dates start parsed.** The image parses the English date patterns once, so a fresh run formats an English date in about 4 ms. The first `DateTimeFormat` for another locale parses its patterns in the cell, which took 2 s for `de` and costs fuel. A session pays it once.

> **Bundlers**
>
> The package ships three library variants, each with JavaScript and TypeScript builds, and a TypeScript build of each with Intl and Temporal. Supply a compiled `WebAssembly.Module` as `module` when the host handles loading.
