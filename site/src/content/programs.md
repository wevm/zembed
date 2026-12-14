# Register a program

Register a named program with one or more actions. A host and its JavaScript guests can call the same action. Validate each JSON input before acting on it. A handler runs with the host’s authority.

**Example: quote a pair of items.** The host asks for one price. The guest doubles the same price and saves the total in the private workspace.

```js
// Register the action once for both callers.
import { Sandbox } from 'zembed'
import { program } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  programs: [program({ name: 'market', actions: { price: () => 21 } })],
})
console.log(await sandbox.market.price())
const result = await sandbox.js.exec({
  source: `
    const total: number = 2 * await sandbox.market.price()
    const path = 'quote'
    await sandbox.fs.writeText({ path, text: String(total) })
    const quote = await sandbox.fs.readText({ path })
    if (!quote.truncated) text(quote.text)
  `,
})
console.log(result.output)
```

```zig
// The callback returns a JSON number as bytes.
const Market = struct {
    fn price(_: ?*anyopaque, _: std.Io, _: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        return .{ .value = "21" };
    }
};
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .programs = &.{sdk.program(.{
        .name = "market",
        .actions = &.{.{ .name = "price", .run = Market.price }},
    })},
});
defer sandbox.deinit();
var result = try sandbox.js.exec(.{ .source =
    \\const total = 2 * await sandbox.market.price()
    \\const path = 'quote'
    \\await sandbox.fs.writeText({ path, text: String(total) })
    \\const quote = await sandbox.fs.readText({ path })
    \\if (!quote.truncated) text(quote.text)
});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Register a handler that returns a future.
let sandbox = Sandbox::with_program(
    sandbox::program("market").action("price", |_, _| async { Ok(zembed::json!(21)) }),
)?;
let result = sandbox.js.exec("const total = 2 * await sandbox.market.price()
    const path = 'quote'
    await sandbox.fs.writeText({ path, text: String(total) })
    const quote = await sandbox.fs.readText({ path })
    if (!quote.truncated) text(quote.text)").await?;
assert_eq!(result.output, [zembed::Output::Text("42".into())]);
```

The guest emits `42`. Guest `readText` returns only `text` and `truncated`. Guest `writeText` returns only `status`. The host retains the richer file handles for [guarded edits](#stores).

> **Program grants**
>
> A [scope](#permissions) grants a whole program. Put actions that need different grants in separate programs.
