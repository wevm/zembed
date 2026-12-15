# Permissions

Permissions decide what the installed tools may reach: file paths, environment variables and network hosts. Pass them to `Sandbox.create`, and narrow them on a [view](#scopes). Permissions grant access and never install a tool.

|Field|Grants|Default|
|---|---|---|
|`read`|Reading files at or under each absolute path|`['/work']`|
|`write`|Changing files at or under each absolute path|`['/work']`|
|`env`|Keeping only these [environment variable](#environment) names|Every variable the sandbox was given|
|`net`|Guest `fetch` to these exact hostnames over HTTPS|`[]`|

**File roots.** A value that names `read` or `write` replaces both lists, so `{ read: [], write: [] }` denies all file access. A value with only `env` or `net` leaves the file roots unchanged. Guarded edits need read access as well as write access.

**Refusals.** A refused path or host throws an error inside the script, which the script can catch, and the run continues.

The message is `Tool failed` in TypeScript and `Denied` in Zig and Rust. A call to a tool the view lacks stops the run with `denied` instead, as [Scopes and views](#scopes) shows.

**Network hosts.** A hostname is lowercase letters, digits, dots and hyphens. Guest `fetch` sends a plain HTTPS GET with no port or credentials, rechecks each redirect, follows at most five and reads at most 1 MiB.

It needs the `web` or `node` [library](#libraries). The Zig and Rust SDKs check and report the list but have no HTTPS transport yet, so guest `fetch` is denied there.

**Example: allow one output file.** The script may read all of `/work` but write only `/work/report.txt`. A write elsewhere throws inside the script.

```ts
// Write inside the write root, then outside it.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  permissions: { read: ['/work'], write: ['/work/report.txt'] }, // [!code highlight]
})

const source = `
  await sandbox.fs.writeFile('report.txt', 'done')
  try {
    await sandbox.fs.writeFile('notes.txt', 'draft')
  } catch (error) {
    text('refused')
  }
`
const result = await sandbox.js.exec(source)

const report = await sandbox.fs.readFile('report.txt', 'utf8')
console.log(result.output, report)
```

```zig
// Write inside the write root, then outside it.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .permissions = .{
        .read = &.{"/work"},
        .write = &.{"/work/report.txt"}, // [!code highlight]
    },
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\await sandbox.fs.writeFile('report.txt', 'done')
    \\try {
    \\  await sandbox.fs.writeFile('notes.txt', 'draft')
    \\} catch (error) {
    \\  text('refused')
    \\}
, .{});
defer result.deinit();

const expect = std.testing.expectEqualStrings;
try expect("refused", result.output[0].text);
var buf: [16]u8 = undefined;
const report = try sandbox.fs.readFile(.{
    .path = "report.txt",
    .buffer = &buf,
});
try expect("done", report);
```

```rust
// Write inside the write root, then outside it.
let sandbox = Sandbox::create(sandbox::Create {
    permissions: Some(sandbox::files::Permissions {
        read: Some(vec!["/work".into()]),
        write: Some(vec!["/work/report.txt".into()]), // [!code highlight]
        ..Default::default()
    }),
    ..Default::default()
})?;

let source = "
    await sandbox.fs.writeFile('report.txt', 'done')
    try {
      await sandbox.fs.writeFile('notes.txt', 'draft')
    } catch (error) {
      text('refused')
    }
";
let result = sandbox.js.exec(source).await?;

assert_eq!(result.output, [zembed::Output::Text("refused".into())]);
assert_eq!(sandbox.fs.read_file(b"report.txt", None)?, b"done");
```

The script catches the refused write and prints `refused`. The first write stays, so the host reads `done`.

**Example: list the allowed hosts.** The owner allows two hosts. A view keeps one, and asking for the other again fails.

```ts
// Keep one host on a view, then ask for the other again.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create({
  permissions: { net: ['api.example.org', 'cdn.example.org'] },
})

const keep = { permissions: { net: ['api.example.org'] } }
const api = sandbox.scope(keep) // [!code highlight]
console.log(api.capabilities.net)

try {
  api.scope({ permissions: { net: ['cdn.example.org'] } })
} catch (error) {
  if (error instanceof Sandbox.HostError) console.log(error.code)
}
```

```zig
// Keep one host on a view, then ask for the other again.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .permissions = .{
        .net = &.{ "api.example.org", "cdn.example.org" },
    },
});
defer sandbox.deinit();

// [!code highlight:3]
const api = try sandbox.scope(.{
    .permissions = .{ .net = &.{"api.example.org"} },
});
const net = api.capabilities.net;
try std.testing.expectEqualStrings("api.example.org", net[0]);

const wider = api.scope(.{
    .permissions = .{ .net = &.{"cdn.example.org"} },
});
try std.testing.expectError(error.Denied, wider);
```

```rust
// Keep one host on a view, then ask for the other again.
let net = |hosts: &[&str]| sandbox::files::Permissions {
    net: Some(hosts.iter().map(|host| host.to_string()).collect()),
    ..Default::default()
};
let sandbox = Sandbox::create(sandbox::Create {
    permissions: Some(net(&["api.example.org", "cdn.example.org"])),
    ..Default::default()
})?;
let only = |host: &str| sandbox::Scope {
    permissions: Some(net(&[host])),
    ..Default::default()
};

let api = sandbox.scope(only("api.example.org"))?; // [!code highlight]
assert_eq!(api.capabilities().net, ["api.example.org"]);

let wider = api.scope(only("cdn.example.org"));
assert!(matches!(wider, Err(sandbox::HostError::Denied)));
```

The view lists only `api.example.org`. The wider scope fails with `denied`, and the file roots stay at `/work`.

> **Tools carry authority**
>
> Permissions bound the built-in tools. A [custom tool](#custom-tools) runs with the host's authority, so its handler checks its own inputs.
