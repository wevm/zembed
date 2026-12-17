# Permissions

Permissions decide what the installed tools may reach: file paths, environment variables and network hosts. Pass them to `Sandbox.create`, and narrow them on a [view](#scopes). Permissions grant access and never install a tool.

|Field|Grants|Default|
|---|---|---|
|`read`|Reading files at or under each absolute path|`['/work']`|
|`write`|Changing files at or under each absolute path|`['/work']`|
|`env`|Keeping only these [environment variable](#environment) names|Every variable the sandbox was given|
|`net`|Guest `fetch` to these exact hostnames over HTTPS, through the [network](#network) tool|`[]`|

**File roots.** A value that names `read` or `write` replaces both lists, so `{ read: [], write: [] }` denies all file access. A value with only `env` or `net` leaves the file roots unchanged. Guarded edits need read access as well as write access.

**Refusals.** A refused path or host throws an error inside the script, which the script can catch, and the run continues.

A refused path reads `Tool failed` in TypeScript and `Denied` in Zig and Rust. A refused host reads `Denied` in every SDK. A call to a tool the view lacks stops the run with `denied` instead, as [Scopes and views](#scopes) shows.

**Network hosts.** A hostname is lowercase letters, digits, dots and hyphens. A host grant requires the [network](#network) tool, which sends each hop through the application's transport. The sandbox rechecks each redirect, follows at most five and reads at most 1 MiB.

**Example: allow one output file.** The script may read all of `/work` but write only `/work/report.txt`. Its write to a notes file throws inside the script.

```ts
// Write the report, then try to write notes beside it.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  permissions: { read: ['/work'], write: ['/work/report.txt'] }, // [!code highlight]
})

const result = await sandbox.js.exec(`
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
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .permissions = .{
        .read = &.{"/work"},
        .write = &.{"/work/report.txt"}, // [!code highlight]
    },
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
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
let sandbox = Sandbox::create(sandbox::Create {
    permissions: Some(sandbox::files::Permissions {
        read: Some(vec!["/work".into()]),
        write: Some(vec!["/work/report.txt".into()]), // [!code highlight]
        ..Default::default()
    }),
    ..Default::default()
})?;

let result = sandbox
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
let sandbox = try await Sandbox.create(
  Create(
    permissions: Permissions(
      read: ["/work"], write: ["/work/report.txt"])))

let result = try await sandbox.js.exec(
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

The report write succeeds, and the script catches the refused notes write and prints `notes.txt refused`.

**Example: narrow the allowed hosts.** The owner allows a price API and an image CDN through one transport. A pricing view keeps only the API, so asking for the CDN again fails.

```ts
// Keep one host on a view, then ask for the other again.
import { Sandbox } from 'zembed'
import { network } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  permissions: {
    net: ['prices.example.com', 'images.example.com'],
  },
  tools: [network({ transport: fetch })],
})

const pricing = sandbox.scope({
  permissions: { net: ['prices.example.com'] },
})
try {
  // [!code highlight:3]
  pricing.scope({
    permissions: { net: ['images.example.com'] },
  })
} catch (error) {
  if (error instanceof Sandbox.HostError) console.log(error.code)
  // denied
}
```

```zig
// Keep one host on a view. `Http.send` wraps the application's HTTP client.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .permissions = .{
        .net = &.{ "prices.example.com", "images.example.com" },
    },
    .tools = &.{sdk.network(.{ .send = Http.send })},
});
defer sandbox.deinit();

const pricing = try sandbox.scope(.{
    .permissions = .{ .net = &.{"prices.example.com"} },
});
// [!code highlight:3]
try std.testing.expectError(error.Denied, pricing.scope(.{
    .permissions = .{ .net = &.{"images.example.com"} },
}));
```

```rust
// Keep one host on a view. `http::send` wraps the application's HTTP client.
let hosts = |names: &[&str]| sandbox::files::Permissions {
    net: Some(names.iter().map(|name| name.to_string()).collect()),
    ..Default::default()
};
let sandbox = Sandbox::create(sandbox::Create {
    permissions: Some(hosts(&[
        "prices.example.com",
        "images.example.com",
    ])),
    tools: vec![sandbox::network(http::send)],
    ..Default::default()
})?;

let pricing = sandbox.scope(sandbox::Scope {
    permissions: Some(hosts(&["prices.example.com"])),
    ..Default::default()
})?;
assert!(matches!(
    // [!code highlight:4]
    pricing.scope(sandbox::Scope {
        permissions: Some(hosts(&["images.example.com"])),
        ..Default::default()
    }),
    Err(sandbox::HostError::Denied)
));
```

```swift
// Keep one host on a view. `send` wraps an HTTP client.
let sandbox = try await Sandbox.create(
  Create(
    tools: [network(send)],
    permissions: Permissions(
      net: ["prices.example.com", "images.example.com"])))

let pricing = try sandbox.scope(
  Scope(permissions: Permissions(net: ["prices.example.com"])))
do {
  // [!code highlight:2]
  _ = try pricing.scope(
    Scope(permissions: Permissions(net: ["images.example.com"])))
} catch {
  print(error) // denied
}
```

The wider scope fails with `denied`, since the pricing view no longer holds `images.example.com`.

> **Tools carry authority**
>
> Permissions bound the built-in tools. A [custom tool](#custom-tools) runs with the host's authority, so its handler checks its own inputs.
