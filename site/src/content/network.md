# Network

A script reaches the network only through a host transport, and only for hosts in [`permissions.net`](#permissions).

```mermaid
flowchart LR
  fetch["fetch · curl<br/>urllib.request"] --> grant["Grant check<br/>https, exact host"]
  grant --> transport["Host transport"]
  transport -->|"redirect, at most 5"| grant
```

Register the transport with `network()`. JavaScript calls `fetch`, the [shell](#shell) runs `curl` and [Python](#python) uses `urllib.request`. `fetch` needs the `web` or `node` [library](#libraries). The transport sends one hop and never follows a redirect itself.

|Check on every hop|Refusal|
|---|---|
|`https`, no credentials, port 443|`Denied`|
|Hostname exactly in `permissions.net`|`Denied`|
|At most five redirects|`Denied`|
|Final body at most 1 MiB|`Limit`|

**Example: fetch a price.** The transport answers locally with a unit price.

```ts
// Register a transport, then fetch through it from a script.
import { Runtime } from 'zembed'
import { javascript, network } from 'zembed/tools'

await using runtime = await Runtime.create({
  permissions: { net: ['api.example.org'] },
  tools: [
    javascript({ lib: ['web'] }),
    network({ transport: async () => new Response('21') }), // [!code highlight]
  ],
})

const result = await runtime.js.exec(`
  const res = await fetch('https://api.example.org/price')
  text(2 * Number(await res.text()))
`)
console.log(result.output) // [{ type: 'text', text: '42' }]
```

```zig
// Register a transport, then fetch through it from a script.
const Price = struct {
    fn send(_: ?*anyopaque, _: std.Io, hop: sdk.Runtime.Network.Hop) std.Io.Cancelable!sdk.Runtime.Network.Reply {
        const body = hop.allocator.dupe(u8, "21") catch return .{ .message = "Tool failed" };
        return .{ .response = .{ .status = 200, .body = body } };
    }
};

var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .permissions = .{ .net = &.{"api.example.org"} },
    .tools = &.{
        sdk.javascript(.{ .lib = &.{.web} }),
        sdk.network(.{ .send = Price.send }), // [!code highlight]
    },
});
defer runtime.deinit();

var result = try runtime.js.exec(
    \\const res = await fetch('https://api.example.org/price')
    \\text(2 * Number(await res.text()))
, .{});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 42
```

```rust
// Register a transport, then fetch through it from a script.
use zembed::net::Response;
use zembed::runtime::{JavaScriptOptions, Library};

let runtime = Runtime::create(runtime::Create {
    permissions: Some(runtime::files::Permissions {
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
        runtime::network(|_| async {
            Ok(Response {
                status: 200,
                location: None,
                body: b"21".to_vec(),
            })
        }),
    ],
    ..Default::default()
})?;

let result = runtime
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
let runtime = try await Runtime.create(
  Create(
    tools: [
      javascript(JavaScriptOptions(lib: [.web])),
      // [!code highlight:3]
      network { _ in
        Response(status: 200, body: Array("21".utf8))
      },
    ],
    permissions: Permissions(net: ["api.example.org"])))

let result = try await runtime.js.exec(
  """
  const res = await fetch('https://api.example.org/price')
  text(2 * Number(await res.text()))
  """)
precondition(result.output == [.text("42")])
```

The transport sees one request, and the script prints `42`.

**A store keeps network receipts.** Name a run with `id`, and each hop saves under that name and its position. The runtime claims a hop before sending and saves the reply before the script reads it.

|Store holds|Rerun|
|---|---|
|A saved reply|Returns it without sending|
|A claim without a reply|Refuses with `Uncertain`|
|Another URL at that position|Refuses with `Conflict`|
|Nothing|Sends and saves the hop|

**Example: rerun a job after its owner restarts.** A new owner reruns `job-1` and reads the saved reply.

```ts
// Save the hop under a name, then replay it on a new owner.
import { Runtime } from 'zembed'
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

await using first = await Runtime.create(options)
await first.js.exec(job, { id: 'job-1' }) // [!code highlight]
await first.close()

await using second = await Runtime.restore(options)
const result = await second.js.exec(job, { id: 'job-1' }) // [!code highlight]
console.log(result.output, sent) // [{ type: 'text', text: '21' }] 1
```

```zig
// Save the hop under a name, then replay it on a new owner.
var store = try sdk.stores.memory(init.gpa, init.io);
defer store.deinit();
const options: sdk.Runtime.Create = .{
    .store = &store,
    .permissions = .{ .net = &.{"api.example.org"} },
    .tools = &.{
        sdk.javascript(.{ .lib = &.{.web} }),
        sdk.network(.{ .send = Price.send }),
    },
};
const job = "text(await (await fetch('https://api.example.org/price')).text())";

var first = try sdk.Runtime.create(init.gpa, init.io, options);
var sent = try first.js.exec(job, .{ .id = "job-1" }); // [!code highlight]
sent.deinit();
first.deinit();

var second = try sdk.Runtime.restore(init.gpa, init.io, options);
defer second.deinit();
var result = try second.js.exec(job, .{ .id = "job-1" }); // [!code highlight]
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text}); // 21
```

```rust
// Replay a named hop. `web()` and `price` are the library and transport above.
let store = runtime::Store::memory()?;
let options = || runtime::Create {
    store: Some(store.clone()),
    permissions: Some(runtime::files::Permissions {
        net: Some(vec!["api.example.org".into()]),
        ..Default::default()
    }),
    tools: vec![web(), runtime::network(price)],
    ..Default::default()
};
let job = "text(await (await fetch('https://api.example.org/price')).text())";

let first = Runtime::create(options())?;
let named = || runtime::Exec::default().id("job-1");
first.js.exec_with(job, named()).await?; // [!code highlight]
drop(first);

let second = Runtime::restore(options())?;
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

let first = try await Runtime.create(options)
_ = try await first.js.exec(job, Exec(id: "job-1")) // [!code highlight]
first.close()

let second = try await Runtime.restore(options)
let result = try await second.js.exec(job, Exec(id: "job-1")) // [!code highlight]
precondition(result.output == [.text("21")])
```

The second owner prints `21`, and the transport counts one request.

**Settle a lost reply from evidence.** `runtime.net.uncertain()` lists older owners' open claims. `runtime.net.reconcile(id, reply)` saves the confirmed reply, and `null` releases a request that never arrived.

> **A transport carries authority**
>
> The transport runs with the host's authority. The runtime checks the URL, but the transport chooses headers, proxies and certificates.
