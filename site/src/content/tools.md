# Host tools

Register a function under the name the guest will call. The function accepts one JSON value and returns a JSON value or a promise. Validate the argument before acting on it.

In JavaScript, the handler’s second argument carries the cell-local `id` and an abort `signal`. Zig passes `sdk.Call` and cancellable `Io`. Rust passes the ID and a JSON value to a closure that returns a future.

If a handler throws or rejects, the guest can catch `Tool failed`. The original host exception stays private. A call to an ungranted name instead ends a fresh run with `permission-denied`.

**Example: extract failing files from a build log.**

```js
// Expose the current build log and return only failing files.
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({
    tools: {
      log(build) {
        if (build !== 'current') throw Error('Unknown build')
        return ['a.ts: error', 'b.ts: ok', 'a.ts: error']
      },
    },
  })],
})
const result = await os.js.exec({
  source: `
    const log = await tools.log('current')
    const errors = log.filter(line => line.endsWith(': error'))
    text([...new Set(errors.map(line => line.split(':')[0]))])
  `,
})
console.log(result.output)
```

```zig
// The callback returns JSON bytes, not a Zig array.
const Log = struct {
    fn read(_: ?*anyopaque, _: std.Io, call: sdk.Call) std.Io.Cancelable!sdk.Answer {
        if (!std.mem.eql(u8, call.input, "\"current\""))
            return .{ .message = "Unknown build" };
        return .{ .value =
            \\["a.ts: error","b.ts: ok","a.ts: error"]
        };
    }
};
var os = try sdk.Os.create(init.gpa, init.io, .{
    .programs = .{sdk.javascript(.{ .tools = &.{"log"}, .tool = Log.read })},
});
defer os.deinit();
var result = try os.js.exec(.{ .source =
    \\const log = await tools.log('current')
    \\const errors = log.filter(line => line.endsWith(': error'))
    \\text([...new Set(errors.map(line => line.split(':')[0]))])
});
defer result.deinit();
std.debug.print("{s}\n", .{result.output[0].text});
```

```rust
// Register the closure once on the owner.
let log: zembed::Tool<'static> = Box::new(|_, build| Box::pin(async move {
    if build != "current" { return Err("Unknown build".into()); }
    Ok(zembed::json!(["a.ts: error", "b.ts: ok", "a.ts: error"]))
}));
let os = Os::create(os::Create {
    programs: [os::javascript([("log".into(), log)].into())],
    ..Default::default()
})?;
let result = os.js.exec(os::Exec {
    source: "const log = await tools.log('current')
        const errors = log.filter(line => line.endsWith(': error'))
        text([...new Set(errors.map(line => line.split(':')[0]))])",
    ..Default::default()
}).await?;
assert_eq!(result.output, [zembed::Output::Text(r#"["a.ts"]"#.into())]);
```

The guest reads three lines and emits `["a.ts"]` once.

> **Concurrent calls**
>
> A guest can issue several calls with `Promise.all`. The fresh-run driver checks the whole batch before dispatch. A denied sibling prevents that batch from starting.
