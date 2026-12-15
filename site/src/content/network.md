# Network

A script reaches the network only through a transport the application registers, and only for the hosts in [`permissions.net`](#permissions). The sandbox opens no sockets itself.

Register the transport with `network({ transport })` from `zembed/tools`. Zig passes `sdk.network(.{ .send })`, and Rust passes `sandbox::network(transport)`. The tool installs the namespace `net`, which guest `fetch` calls. Guest `fetch` needs the `web` or `node` [library](#libraries).

The transport sends one hop and never follows a redirect itself. In TypeScript it takes a `Request` and returns a `Response`, so `fetch` fits. In Zig and Rust it takes a URL and returns a status, a `Location` value and the body.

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

The transport sees one request, and the script prints `42`.

> **A transport carries authority**
>
> The transport runs with the host's authority. The sandbox checks the URL, but the transport decides which headers, proxies and certificates a request uses.
