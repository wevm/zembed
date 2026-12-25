# Permissions

Permissions decide which file paths, environment variables and network hosts the installed tools may reach.

```mermaid
flowchart LR
  call["Tool call"] --> check["Check grant<br/>path · variable · host"]
  check -->|"granted"| resource["Resource"]
  check -->|"refused"| error["Error the<br/>script can catch"]
```

`read` and `write` list absolute path roots, `/work` by default. Naming either replaces both. `env` keeps the named [variables](#environment), and `net` lists exact HTTPS hosts for the [network](#network) tool.

Pass permissions to `Runtime.create` and narrow them on a [view](#scopes). They never install a tool. A refused path or host throws inside the script, and the run continues.

**Example: allow one output file.** The script may write only `/work/report.txt`, so its notes write throws.

```ts
// Write the report, then try to write notes beside it.
import { Runtime } from 'zembed'

await using runtime = await Runtime.create({
  permissions: { read: ['/work'], write: ['/work/report.txt'] }, // [!code highlight]
})

const result = await runtime.js.exec(`
  await tools.fs.writeFile('report.txt', 'Sales up 4%')
  try {
    await tools.fs.writeFile('notes.txt', 'draft')
  } catch {
    text('notes.txt refused')
  }
`)
console.log(result.status, result.output)
// ok [{ text: 'notes.txt refused', type: 'text' }]
```

```zig
// Write the report, then try to write notes beside it.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .permissions = .{
        .read = &.{"/work"},
        .write = &.{"/work/report.txt"}, // [!code highlight]
    },
});
defer runtime.deinit();

var result = try runtime.js.exec(
    \\await tools.fs.writeFile('report.txt', 'Sales up 4%')
    \\try {
    \\  await tools.fs.writeFile('notes.txt', 'draft')
    \\} catch {
    \\  text('notes.txt refused')
    \\}
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
// notes.txt refused
```

```rust
// Write the report, then try to write notes beside it.
let runtime = Runtime::create(runtime::Create {
    permissions: Some(runtime::files::Permissions {
        read: Some(vec!["/work".into()]),
        write: Some(vec!["/work/report.txt".into()]), // [!code highlight]
        ..Default::default()
    }),
    ..Default::default()
})?;

let result = runtime
    .js
    .exec(
        "
    await tools.fs.writeFile('report.txt', 'Sales up 4%')
    try {
      await tools.fs.writeFile('notes.txt', 'draft')
    } catch {
      text('notes.txt refused')
    }
",
    )
    .await?;
assert_eq!(
    result.output,
    [zembed::Output::Text("notes.txt refused".into())]
);
```

```swift
// Write the report, then try to write notes beside it.
// [!code highlight:4]
let runtime = try await Runtime.create(
  Create(
    permissions: Permissions(
      read: ["/work"], write: ["/work/report.txt"])))

let result = try await runtime.js.exec(
  """
  await tools.fs.writeFile('report.txt', 'Sales up 4%')
  try {
    await tools.fs.writeFile('notes.txt', 'draft')
  } catch {
    text('notes.txt refused')
  }
  """)
precondition(result.output == [.text("notes.txt refused")])
```

The report write succeeds, and the script prints `notes.txt refused`.

**Example: narrow the allowed hosts.** A pricing view keeps only the price API, so asking for the image CDN again fails.

```ts
// Keep one host on a view, then ask for the other again.
import { Runtime } from 'zembed'
import { network } from 'zembed/tools'

await using runtime = await Runtime.create({
  permissions: {
    net: ['prices.example.com', 'images.example.com'],
  },
  tools: [network({ transport: fetch })],
})

const pricing = runtime.scope({
  permissions: { net: ['prices.example.com'] },
})
try {
  // [!code highlight:3]
  pricing.scope({
    permissions: { net: ['images.example.com'] },
  })
} catch (error) {
  if (error instanceof Runtime.HostError) console.log(error.code)
  // denied
}
```

```zig
// Keep one host on a view. `Http.send` wraps the application's HTTP client.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .permissions = .{
        .net = &.{ "prices.example.com", "images.example.com" },
    },
    .tools = &.{sdk.network(.{ .send = Http.send })},
});
defer runtime.deinit();

const pricing = try runtime.scope(.{
    .permissions = .{ .net = &.{"prices.example.com"} },
});
// [!code highlight:3]
try std.testing.expectError(error.Denied, pricing.scope(.{
    .permissions = .{ .net = &.{"images.example.com"} },
}));
```

```rust
// Keep one host on a view. `http::send` wraps the application's HTTP client.
let hosts = |names: &[&str]| runtime::files::Permissions {
    net: Some(names.iter().map(|name| name.to_string()).collect()),
    ..Default::default()
};
let runtime = Runtime::create(runtime::Create {
    permissions: Some(hosts(&[
        "prices.example.com",
        "images.example.com",
    ])),
    tools: vec![runtime::network(http::send)],
    ..Default::default()
})?;

let pricing = runtime.scope(runtime::Scope {
    permissions: Some(hosts(&["prices.example.com"])),
    ..Default::default()
})?;
assert!(matches!(
    // [!code highlight:4]
    pricing.scope(runtime::Scope {
        permissions: Some(hosts(&["images.example.com"])),
        ..Default::default()
    }),
    Err(runtime::HostError::Denied)
));
```

```swift
// Keep one host on a view. `send` wraps an HTTP client.
let runtime = try await Runtime.create(
  Create(
    tools: [network(send)],
    permissions: Permissions(
      net: ["prices.example.com", "images.example.com"])))

let pricing = try runtime.scope(
  Scope(permissions: Permissions(net: ["prices.example.com"])))
do {
  // [!code highlight:2]
  _ = try pricing.scope(
    Scope(permissions: Permissions(net: ["images.example.com"])))
} catch {
  print(error) // denied
}
```

The wider scope fails with `denied`.

> **Tools carry authority**
>
> Permissions bound the built-in tools. A [custom tool](#custom-tools) runs with the host's authority, so its handler checks its own inputs.
