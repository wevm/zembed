# Intl and Temporal

One optional image adds `Intl` for formatting and `Temporal` for calendar dates to a runtime that names it.

```mermaid
flowchart LR
  file["Locale file"] -->|"locales"| runtime["Runtime<br/>one copy"]
  runtime -->|"locale tag"| cells["Every cell"]
```

`lib` takes `esnext.intl` or `esnext.temporal`, and either name selects the image with both APIs. Combine it with `web` or `node`. The TypeScript host fetches the image only for a runtime that names it. Native hosts link it at build time with `-Dintl=true` or the Rust `intl` feature.

**The image costs only the runtimes that request it.** Each typed Intl module takes about 7 MB, and its realm holds 50 MiB of heap.

**Example: compute and format an invoice due date.** `Temporal` adds 30 days, and `Intl` writes the date in US English.

```ts
// Add Intl and Temporal to the Node library.
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [javascript({ lib: ['node', 'esnext.intl'] })], // [!code highlight]
})

const result = await runtime.js.exec(`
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .lib = &.{ .node, .@"esnext.intl" } })}, // [!code highlight]
});
defer runtime.deinit();

var result = try runtime.js.exec(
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
let runtime = Runtime::with_tool(runtime::JavaScriptOptions {
    // [!code highlight:1]
    lib: vec![runtime::Library::Node, runtime::Library::EsnextIntl],
    ..Default::default()
})?;

let result = runtime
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
let runtime = try await Runtime.create(
  Create(tools: [
    javascript(JavaScriptOptions(lib: [.node, .esnextIntl])) // [!code highlight]
  ]))

let result = try await runtime.js.exec(
  """
  const issued = Temporal.PlainDate.from('2026-12-15')
  const due = issued.add({ days: 30 })
  const style = { dateStyle: 'long' }
  text(new Intl.DateTimeFormat('en-US', style).format(due))
  """)

precondition(result.output == [.text("January 14, 2027")])
```

The run emits `January 14, 2027`.

**Locales arrive as files.** Numbers and plural rules format in English and in each locale whose file the host passes in `locales`. The TypeScript package ships the 59 files as `zembed/intl/<tag>.zint`. A file with a wrong tag or checksum fails creation with `invalid-locale`.

**Example: format an invoice total in German.** The runtime reads `de.zint` and formats the total with German separators.

```ts
// Supply German number data to the Intl module.
import * as Fs from 'node:fs/promises'
import { Runtime } from 'zembed'
import { javascript } from 'zembed/tools'

const de = await Fs.readFile(
  new URL(import.meta.resolve('zembed/intl/de.zint')),
)
await using runtime = await Runtime.create({
  tools: [javascript({ lib: ['esnext.intl'], locales: { de } })], // [!code highlight]
})
const result = await runtime.js.exec(
  `text(new Intl.NumberFormat('de-DE').format(1234.5))`,
)
console.log(result.output)
// [{ text: '1.234,5', type: 'text' }]
```

```zig
// Supply German number data to the linked Intl realm.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{
        .lib = &.{.@"esnext.intl"},
        .locales = &.{.{ .tag = "de", .bytes = de }}, // [!code highlight]
    })},
});
defer runtime.deinit();
```

```rust
// Supply German number data to the linked Intl realm.
let runtime = Runtime::with_tool(runtime::JavaScriptOptions {
    lib: vec![runtime::Library::EsnextIntl],
    locales: [("de".to_owned(), de.into())].into(), // [!code highlight]
    ..Default::default()
})?;
```

```swift
// Supply German number data to the linked Intl realm.
let runtime = try await Runtime.create(
  Create(tools: [
    javascript(JavaScriptOptions(lib: [.esnextIntl], locales: ["de": de])) // [!code highlight]
  ]))
```

The run emits `1.234,5`. Without `de`, the same call returns `1,234.5`, since a locale without a file falls back to English.

**A native host names every built-in locale at once.** `locales.builtin` serves the 59 files the native build embeds.

```zig
// Serve every locale the native build embeds.
var builtin = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{sdk.javascript(.{ .locales = sdk.locales.builtin })}, // [!code highlight]
});
defer builtin.deinit();
```

```rust
// Serve every locale the native core embeds.
let builtin = Runtime::with_tool(runtime::JavaScriptOptions {
    locales: runtime::Locales::builtin(), // [!code highlight]
    ..Default::default()
})?;
```

```swift
// Serve every locale the native core embeds.
let builtin = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(locales: .builtin))]))
```

**A snapshot binds its locale files.** A restore under other, missing or extra files fails with `stale-snapshot`, and the message names the locale.

**Dates, lists and relative times format English only.** A setup image adds a locale from its script in `src/lib/intl/locales/<tag>.js`.

**Example: format a German date with an image.** The image runs the German script once on the linked Intl realm.

```ts
// Build an image that adds German to the Intl module.
const german = await Fs.readFile(
  new URL('../../../src/lib/intl/locales/de.js', import.meta.url),
)
const image = await Image.build({
  lib: ['esnext.intl'],
  scripts: [german.toString()],
})
await using runtime = await Runtime.create({
  tools: [javascript({ image })],
})
```

```zig
// Build an image that adds German to the linked Intl realm.
const image = try sdk.images.build(gpa, .{ .scripts = &.{@embedFile("intl_de")} });
defer gpa.free(image);
var german = try Runtime.create(gpa, io, .{ .tools = &.{sdk.javascript(.{ .image = image })} });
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
let german = Runtime::with_tool(runtime::JavaScriptOptions {
    image: Some(bytes.into()),
    ..Default::default()
})?;
```

A long `de-DE` date of `0` then returns `1. Januar 1970`, where the linked image returns `January 1, 1970`.

> **First use**
>
> A TypeScript runtime with `node` and Intl took 30 ms to create and 89 ms for its first run. Later fresh runs took a median of 2.4 ms.
