# Resource limits

Limits bound how much work and memory one run may use. Set them on the sandbox, lower them on a [view](#scopes), and lower them again for a single run.

|Limit|Counts|Default|Ceiling|
|---|---|---|---|
|`fuel`|Interpreter work, including setup|100 million units|10 billion units|
|`memoryBytes`|The guest heap|64 MiB|64 MiB, at least 2 MiB|

Fuel counts what the interpreter does, not elapsed time. A slow host tool costs no fuel, so use [cancellation](#cancellation) to bound time. A sandbox may raise its fuel up to the ceiling, and a scope can only lower what its sandbox grants.

A nested run draws on its parent's memory. Every realm shares its image's frozen code and strings, a custom image's included, so they count once, and a Node realm with Intl fits beside its child.

A native host reserves the whole heap up front and commits pages as the heap touches them. In WebAssembly, linear memory never shrinks, so the heap starts small and grows on demand. It leaves the frozen code and strings out, since every realm reads them from the image.

|WebAssembly heap|Size|
|---|---|
|First size|The realm, two collection windows of 896 KiB and a 64 KiB reserve|
|Each step|At least half the heap's own bytes, in whole 64 KiB pages|
|Ceiling|`memoryBytes`, 64 MiB by default|

Below its collection budget, the heap grows in place of a collection, so it collects as often as a full-size heap. Past the budget it collects first and grows only for what stays live. A run that needs more than `memoryBytes` stops with `limited` and names `memoryBytes`.

A step can move the heap, which then briefly holds its old and new bytes. Earlier releases reserved all of `memoryBytes` in linear memory for each cell. Linear memory and resident size now follow the heap a run uses, so a host that sized an isolate by `memoryBytes` sees smaller numbers.

A checkpoint restores only in a sandbox with the grants that saved it, fuel included. To restore a checkpoint saved under the former default, create the sandbox with 10 billion units of fuel.

Every run also has fixed caps. A run and the actions and nested runs it starts make at most 256 action calls, nest at most 16 levels and exchange at most 64 MiB of JSON. A run emits at most 16 MiB of output. Reaching a cap stops the run with `limited` and names `operations` or `outputBytes`.

Fresh runs take an exact positive fuel count. Manual cells and sessions need at least 20,000 fuel and round the ceiling down to whole 10,000-unit intervals. A [slice](#slices) decides when the host regains control within that budget.

**Example: stop a busy wait.** The script waits on a flag that nothing sets, and the loop never awaits. One run caps its own fuel at 100,000 units.

```ts
// Cap one run's fuel and stop a loop that never awaits.
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// [!code highlight:7]
const result = await sandbox.js.exec(
  `
  let ready = false
  while (!ready) {}
`,
  { limits: { fuel: 100_000 } },
)

if (result.status === 'limited') console.log(result.limit) // fuel
```

```zig
// Cap one run's fuel and stop a loop that never awaits.
var diag: sdk.Diagnostics = .init(init.gpa);
defer diag.deinit();

try std.testing.expectError(error.Limited, sandbox.js.exec(
    \\let ready = false
    \\while (!ready) {}
, .{
    .limits = .{ .fuel = 100_000 }, // [!code highlight]
    .diagnostics = &diag,
}));
std.debug.print("{s}\n", .{@tagName(diag.limit.?)}); // fuel
```

```rust
// Cap one run's fuel and stop a loop that never awaits.
// [!code highlight:10]
let result = sandbox
    .js
    .exec_with(
        "
    let ready = false
    while (!ready) {}
",
        sandbox::Exec::default().fuel(100_000),
    )
    .await;

assert_eq!(result.unwrap_err().to_string(), "run limited: fuel");
```

```swift
// Cap one run's fuel and stop a loop that never awaits.
do {
  // [!code highlight:6]
  _ = try await sandbox.js.exec(
    """
    let ready = false
    while (!ready) {}
    """,
    Exec(fuel: 100_000))
} catch let RunError.limited(limit, _, _, _) {
  print(limit) // fuel
}
```

The run stops at its ceiling of 100,000 units and reports `fuel`.

## Nested scripts

A script that a run starts through `tools.sh.exec` or `tools.py.exec` borrows half the fuel the run holds and returns what it leaves. Its heap comes out of the run's memory, and it counts as one level toward the 16. A `python -c` inside the shell borrows from the shell the same way.

**Example: stop a hung build.** The cell runs a build script that never ends, then a lint. The cell holds 2,000,000 units of fuel.

```ts
// Stop a hung build script at the fuel of its cell.
import { Sandbox } from 'zembed'
import { javascript, sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [javascript(), sh()],
})

// [!code highlight:8]
const result = await sandbox.js.exec(
  `
  const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
  const lint = await tools.sh.exec('echo clean')
  text(build + ' ' + lint.stdout)
`,
  { limits: { fuel: 2_000_000 } },
)
console.log(result.output) // [{ type: 'text', text: 'Limit clean\n' }]
```

```zig
// Stop a hung build script at the fuel of its cell.
// [!code highlight:5]
var result = try sandbox.js.exec(
    \\const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
    \\const lint = await tools.sh.exec('echo clean')
    \\text(build + ' ' + lint.stdout)
, .{ .limits = .{ .fuel = 2_000_000 } });
defer result.deinit();
std.debug.print("{s}", .{result.output[0].text}); // Limit clean
```

```rust
// Stop a hung build script at the fuel of its cell.
// [!code highlight:10]
let result = sandbox
    .js
    .exec_with(
        "
    const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
    const lint = await tools.sh.exec('echo clean')
    text(build + ' ' + lint.stdout)
",
        sandbox::Exec::default().fuel(2_000_000),
    )
    .await?;
let Some(Output::Text(text)) = result.output.first() else {
    return Err("expected text".into());
};

assert_eq!(text, "Limit clean\n");
```

```swift
// Stop a hung build script at the fuel of its cell.
// [!code highlight:7]
let result = try await sandbox.js.exec(
  """
  const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
  const lint = await tools.sh.exec('echo clean')
  text(build + ' ' + lint.stdout)
  """,
  Exec(fuel: 2_000_000))
guard case .text(let text) = result.output.first else { fatalError("expected text") }

print(text, terminator: "") // Limit clean
```

The build stops at its loan of half the cell's remaining fuel with `Limit`, and the lint runs on what the cell kept.

> **Restore**
>
> A restored cell keeps the fuel it already spent. The [fuel research](https://github.com/wevm/zembed/tree/934955c/specs/javascript/032-sandbox/research) explains the arithmetic.
