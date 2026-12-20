# Intl and Temporal

A harness can format dates, numbers and lists with `Intl` and compute calendar dates with `Temporal`. Both come from one optional image that a sandbox requests by name.

`lib` takes `esnext.intl` and `esnext.temporal`. Either name selects the same image, which holds both APIs. Combine it with `web` or `node`, for example `javascript({ lib: ['node', 'esnext.intl'] })`. A sandbox without either name has no `Intl` and no `Temporal`.

**The TypeScript host loads the image only when requested.** It fetches the typed Intl module for a sandbox that names the library and never for any other. A custom `image` or `module` without Intl fails with `Library mismatch.` when `lib` asks for it.

**Native hosts link the image at build time.** Zig and the Swift xcframework build with `-Dintl=true`, and Rust enables the `intl` feature. `JavaScriptOptions.lib` in Zig and `JavaScriptOptions::lib` in Rust name the libraries a sandbox needs. Swift names them in `JavaScriptOptions(lib:)`. Creation fails with `error.Unsupported`, `HostError::Unsupported` or `HostError.unsupported` when the build lacks one.

**Example: compute and format an invoice due date.** `Temporal` adds 30 days to the issue date, and `Intl` writes the result in US English.

```ts
// Add Intl and Temporal to the Node library.
import { Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript({ lib: ['node', 'esnext.intl'] })], // [!code highlight]
})

const result = await sandbox.js.exec(`
  const issued = Temporal.PlainDate.from('2026-12-15')
  const due = issued.add({ days: 30 })
  const style = { dateStyle: 'long' }
  text(new Intl.DateTimeFormat('en-US', style).format(due))
`)
console.log(result.output)
// [{ text: 'January 14, 2027', type: 'text' }]
```

```zig
// Add Intl and Temporal to the Node library.
// Build with -Dlib=node -Dintl=true, or create fails.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{ .node, .@"esnext.intl" } })}, // [!code highlight]
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\const issued = Temporal.PlainDate.from('2026-12-15')
    \\const due = issued.add({ days: 30 })
    \\const style = { dateStyle: 'long' }
    \\text(new Intl.DateTimeFormat('en-US', style).format(due))
, .{});
defer result.deinit();

std.debug.print("{s}\n", .{result.output[0].text});
// January 14, 2027
```

```rust
// Add Intl and Temporal to the Node library.
// Enable the node and intl features, or creation fails.
let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
    // [!code highlight:1]
    lib: vec![sandbox::Library::Node, sandbox::Library::EsnextIntl],
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec(
        "
    const issued = Temporal.PlainDate.from('2026-12-15')
    const due = issued.add({ days: 30 })
    const style = { dateStyle: 'long' }
    text(new Intl.DateTimeFormat('en-US', style).format(due))
",
    )
    .await?;

assert_eq!(
    result.output,
    [zembed::Output::Text("January 14, 2027".into())]
);
```

```swift
// Add Intl and Temporal to the Node library.
// Build with -Dlib=node -Dintl=true, or creation fails.
let sandbox = try await Sandbox.create(
  Create(tools: [
    javascript(JavaScriptOptions(lib: [.node, .esnextIntl])) // [!code highlight]
  ]))

let result = try await sandbox.js.exec(
  """
  const issued = Temporal.PlainDate.from('2026-12-15')
  const due = issued.add({ days: 30 })
  const style = { dateStyle: 'long' }
  text(new Intl.DateTimeFormat('en-US', style).format(due))
  """)

precondition(result.output == [.text("January 14, 2027")])
```

The run emits `January 14, 2027`.

**The image costs only the sandboxes that request it.** Each typed Intl module is about 7 MB, and its realm holds 50 MiB of heap. Each cell therefore needs a `memoryBytes` limit above 50 MiB. A native `zembed-cell` built with `-Dintl` grows from 2.3 MB to 58 MB.

**English dates start parsed.** The image parses the English date patterns at build time, so the first English `DateTimeFormat` of a fresh run took 4.1 ms. A locale script parses its own patterns while its image builds.

## Locales

**Numbers, plural rules and locales format natively.** `Intl.NumberFormat`, `Intl.PluralRules`, `Intl.Locale`, `Intl.getCanonicalLocales` and `toLocaleString` on numbers run in the engine, from tables of 59 locales that every cell embeds. Plural rules cover every CLDR language. A number in a locale without a table formats as `en-US`.

Dates, lists and relative times format English only, and every other locale falls back to it. The collator orders text by the Unicode root order and by each locale's tailoring, except Japanese, Korean and Chinese.

**A runtime image adds a locale.** `src/lib/intl/locales/<tag>.js` registers one locale's plural rules, numbers, dates, relative time and lists. Pass it to an image build, and every cell of a sandbox on that image formats the locale. The `ja`, `ko` and `zh` scripts also add their collation.

**Example: format an invoice total in German.** The image starts from the linked Intl realm and runs the German script once.

```ts
// Build an image that adds German to the Intl module.
const german = await Fs.readFile(
  new URL('../../../src/lib/intl/locales/de.js', import.meta.url),
)
const image = await Image.build({
  lib: ['esnext.intl'],
  scripts: [german.toString()],
})
await using box = await Sandbox.create({
  tools: [javascript({ image })],
})
```

```zig
// Build an image that adds German to the linked Intl realm.
const image = try sdk.images.build(gpa, .{ .scripts = &.{@embedFile("intl_de")} });
defer gpa.free(image);
var german = try Sandbox.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .image = image })} });
defer german.deinit();
```

```rust
// Build an image that adds German to the linked Intl realm.
let bytes = image::build(&image::BuildOptions {
    scripts: vec![
        include_str!("../../../src/lib/intl/locales/de.js").into(),
    ],
    ..Default::default()
})?;
let german = Sandbox::with_tool(sandbox::JavaScriptOptions {
    image: Some(bytes.into()),
    ..Default::default()
})?;
```

`new Intl.DateTimeFormat('de-DE', { timeZone: 'UTC', dateStyle: 'long' }).format(0)` then returns `1. Januar 1970`, where the linked image returns `January 1, 1970`.

**A build links a locale for every sandbox.** Pass its script after the Intl scripts, as in `zig build -Dintl=true -Dimage-script=src/lib/intl/locales/de.js`. A locale without a script needs its tag in `extra` in `src/lib/intl/build.mjs` and a run of the generators that `src/lib/intl/README.md` names.

> **First use**
>
> A TypeScript sandbox with `node` and Intl took 30 ms to create and 89 ms for its first run. Later fresh runs took a median of 2.4 ms.
