# Network

A script reaches the network only through a transport the application registers, and only for the hosts in [`permissions.net`](#permissions). The sandbox opens no sockets itself.

Register the transport with `network({ transport })` from `zembed/tools`. Zig passes `sdk.network(.{ .send })`, Rust passes `sandbox::network(transport)`, and Swift passes `network { request in ... }`. The tool installs the namespace `net`, which guest `fetch` calls. Guest `fetch` needs the `web` or `node` [library](#libraries).

The transport sends one hop and never follows a redirect itself. In TypeScript it takes a `Request` and returns a `Response`, so `fetch` fits. In Zig, Rust and Swift it takes a URL and returns a status, a `Location` value and the body.

**Every hop passes the grant before the transport sees it.** The sandbox checks the first URL and each redirect target the same way.

|Check|Refusal|
|---|---|
|The URL uses `https`, with no credentials and no port other than 443.|`Denied`|
|The hostname is exactly one of `permissions.net`.|`Denied`|
|A 301, 302, 303, 307 or 308 with a `Location` value is followed at most five times.|`Denied`|
|The final body holds at most 1 MiB.|`Limit`|

Guest `fetch` rejects a refusal with a `TypeError` whose `cause.message` holds the reason. A `net` grant without a registered transport fails creation with `unsupported`, `error.Unsupported` or `HostError::Unsupported`. A [scope](#scopes) that drops `net` stops a run that calls `fetch` with `denied`.

**Example: fetch a price.** The script fetches a unit price from the granted host and prints the total for two units. The transport answers locally.

```ts
// Register a transport, then fetch through it from a script.
import { Sandbox } from 'zembed'
import { javascript, network } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  permissions: { net: ['api.example.org'] },
  tools: [
    javascript({ lib: ['web'] }),
    network({ transport: async () => new Response('21') }), // [!code highlight]
  ],
})

const result = await sandbox.js.exec(`
  const res = await fetch('https://api.example.org/price')
  text(2 * Number(await res.text()))
`)
console.log(result.output) // [{ type: 'text', text: '42' }]
```

```zig
// Register a transport, then fetch through it from a script.
const Price = struct {
    fn send(_: ?*anyopaque, _: std.Io, hop: sdk.Sandbox.Network.Hop) std.Io.Cancelable!sdk.Sandbox.Network.Reply {
        const body = hop.allocator.dupe(u8, "21") catch return .{ .message = "Tool failed" };
        return .{ .response = .{ .status = 200, .body = body } };
    }
};

var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .permissions = .{ .net = &.{"api.example.org"} },
    .tools = &.{
        sdk.javascript(.{ .lib = &.{.web} }),
        sdk.network(.{ .send = Price.send }), // [!code highlight]
    },
});
defer sandbox.deinit();

var result = try sandbox.js.exec(
    \\const res = await fetch('https://api.example.org/price')
    \\text(2 * Number(await res.text()))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Register a transport, then fetch through it from a script.
use zembed::net::Response;
use zembed::sandbox::{JavaScriptOptions, Library};

let sandbox = Sandbox::create(sandbox::Create {
    permissions: Some(sandbox::files::Permissions {
        net: Some(vec!["api.example.org".into()]),
        ..Default::default()
    }),
    tools: vec![
        JavaScriptOptions {
            lib: vec![Library::Web],
            ..Default::default()
        }
        .into(),
        // [!code highlight:7]
        sandbox::network(|_| async {
            Ok(Response {
                status: 200,
                location: None,
                body: b"21".to_vec(),
            })
        }),
    ],
    ..Default::default()
})?;

let result = sandbox
    .js
    .exec(
        "const res = await fetch('https://api.example.org/price')
         text(2 * Number(await res.text()))",
    )
    .await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

```swift
// Register a transport, then fetch through it from a script.
let sandbox = try await Sandbox.create(
  Create(
    tools: [
      javascript(JavaScriptOptions(lib: [.web])),
      // [!code highlight:3]
      network { _ in
        Response(status: 200, body: Array("21".utf8))
      },
    ],
    permissions: Permissions(net: ["api.example.org"])))

let result = try await sandbox.js.exec(
  """
  const res = await fetch('https://api.example.org/price')
  text(2 * Number(await res.text()))
  """)
precondition(result.output == [.text("42")])
```

The transport sees one request, and the script prints `42`.

**A store keeps network receipts.** A sandbox with a [store](#persistence) keeps them beside its private files. Name a run with `exec(source, { id })`, `.id` in Zig, `Exec::id` in Rust or `Exec(id:)` in Swift. Each hop of that run is saved under the name, the order of its `fetch` calls and the hop.

The sandbox claims a hop in the store before the transport sends it, then saves the reply before the script reads it. A rerun with the same name, even on a new owner after `Sandbox.restore`, follows these rules:

|Store holds|Rerun|
|---|---|
|A saved reply|Returns it without sending.|
|A claim without a reply|Refuses with `Uncertain` and never sends again.|
|Another URL at the same position|Refuses with `Conflict`.|
|Nothing|Sends and saves the hop.|

A claim without a reply means the process died after the claim, the transport failed or the reply was lost. The request may have reached the host, so the sandbox never repeats it on its own. Run under a new name to send again. A name requires a store, and an unnamed run saves nothing.

**Example: rerun a job after its owner restarts.** The first owner fetches a price under `job-1`. A new owner reruns the job and reads the saved reply, so the transport sees one request.

```ts
// Save the hop under a name, then replay it on a new owner.
import { Sandbox } from 'zembed'
import { memory } from 'zembed/stores'
import { javascript, network } from 'zembed/tools'

let sent = 0
const options = {
  permissions: { net: ['api.example.org'] },
  store: memory(),
  tools: [
    javascript({ lib: ['web'] }),
    network({
      transport: async () => (sent++, new Response('21')),
    }),
  ],
}
const job = `text(await (await fetch('https://api.example.org/price')).text())`

await using first = await Sandbox.create(options)
await first.js.exec(job, { id: 'job-1' }) // [!code highlight]
await first.close()

await using second = await Sandbox.restore(options)
const result = await second.js.exec(job, { id: 'job-1' }) // [!code highlight]
console.log(result.output, sent) // [{ type: 'text', text: '21' }] 1
```

```zig
// Save the hop under a name, then replay it on a new owner.
var store = try sdk.stores.memory(init.gpa, init.io);
defer store.deinit();
const options: sdk.Sandbox.Create = .{
    .store = &store,
    .permissions = .{ .net = &.{"api.example.org"} },
    .tools = &.{
        sdk.javascript(.{ .lib = &.{.web} }),
        sdk.network(.{ .send = Price.send }),
    },
};
const job = "text(await (await fetch('https://api.example.org/price')).text())";

var first = try sdk.Sandbox.create(init.gpa, init.io, options);
var sent = try first.js.exec(job, .{ .id = "job-1" }); // [!code highlight]
sent.deinit();
first.deinit();

var second = try sdk.Sandbox.restore(init.gpa, init.io, options);
defer second.deinit();
var result = try second.js.exec(job, .{ .id = "job-1" }); // [!code highlight]
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 21
```

```rust
// Replay a named hop. `web()` and `price` are the library and transport above.
let store = sandbox::Store::memory()?;
let options = || sandbox::Create {
    store: Some(store.clone()),
    permissions: Some(sandbox::files::Permissions {
        net: Some(vec!["api.example.org".into()]),
        ..Default::default()
    }),
    tools: vec![web(), sandbox::network(price)],
    ..Default::default()
};
let job = "text(await (await fetch('https://api.example.org/price')).text())";

let first = Sandbox::create(options())?;
let named = || sandbox::Exec::default().id("job-1");
first.js.exec_with(job, named()).await?; // [!code highlight]
drop(first);

let second = Sandbox::restore(options())?;
let result = second.js.exec_with(job, named()).await?; // [!code highlight]
assert_eq!(result.output, [zembed::Output::Text("21".into())]);
```

```swift
// Save the hop under a name, then replay it on a new owner.
// `price` is a transport like the one above.
let options = Create(
  store: try Store.memory(),
  tools: [
    javascript(JavaScriptOptions(lib: [.web])), network(price),
  ],
  permissions: Permissions(net: ["api.example.org"]))
let job = """
  text(await (await fetch('https://api.example.org/price')).text())
  """

let first = try await Sandbox.create(options)
_ = try await first.js.exec(job, Exec(id: "job-1")) // [!code highlight]
first.close()

let second = try await Sandbox.restore(options)
let result = try await second.js.exec(job, Exec(id: "job-1")) // [!code highlight]
precondition(result.output == [.text("21")])
```

The second owner prints `21` from the store, and the transport counts one request.

**A new owner fences the old one.** Each owner of a store takes a higher generation when it opens. An older owner that claims or saves a hop after a newer owner opened the store stops with `OwnershipLost`, and its transport sends nothing.

**A new owner settles a lost reply from evidence.** The application checks the remote host, then records what it found. A rerun returns the recorded reply, or sends the hop again after `null`.

|Call|Effect|
|---|---|
|`sandbox.net.uncertain()`|Lists older owners' claims without a reply, with the name, position, hop and URL.|
|`sandbox.net.reconcile(id, reply)`|Saves the reply the host confirms.|
|`sandbox.net.reconcile(id, null)`|Releases a request that never arrived.|

The live owner cannot settle its own claim (`Denied`). Rust calls them through `sandbox.net()`, and Swift's `reconcile` takes a `Response`.

> **A transport carries authority**
>
> The transport runs with the host's authority. The sandbox checks the URL, but the transport decides which headers, proxies and certificates a request uses.
