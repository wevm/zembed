# Work with hands

A hand is a machine that runs commands for the agent. A script can send it any command through a tool.

```mermaid
flowchart LR
  script["Script"] -->|"any command"| tool["Tool"]
  script -->|"host command"| harness["Harness"]
  tool --> hand["Hand"]
  harness --> hand
```

|Runs in the runtime|Runs on a hand|
|---|---|
|Scripts that read files, call tools and fetch|Any command a tool sends, such as a build or a test|
|The shell's own utilities and Python|Host commands, such as `npm`|

**A tool sends any command.** A [custom tool's](#custom-tools) handler runs in the application, so it can send a command to a hand and return the output. The command can be one the runtime also has, such as `grep` over files on the hand. JavaScript, Python and the shell call it, under `exec` or `spawn`.

**Example: test through a tool.** The shell calls `hand.run` and filters what it returns. A real handler sends the command to its hand, and this one replies with a fixed result.

```ts
// Give scripts a tool that runs commands on a hand.
import { Runtime } from 'zembed'
import { sh, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    sh(),
    tool({
      name: 'hand',
      actions: {
        // [!code highlight:4]
        run: async (command) => {
          console.log(command) // npm test
          return '9 passed\n1 failed\n'
        },
      },
    }),
  ],
})

const result = await runtime.sh.exec(
  "hand.run 'npm test' | grep failed",
)
console.log(result.stdout) // 1 failed
```

```zig
// Give scripts a tool that runs commands on a hand.
const Hand = struct {
    // [!code highlight:4]
    fn run(_: ?*anyopaque, _: std.Io, call: sdk.Invocation) std.Io.Cancelable!sdk.Answer {
        std.debug.print("{s}\n", .{call.input}); // "npm test"
        return .{ .value = "\"9 passed\\n1 failed\\n\"" };
    }
};
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .tools = &.{ sdk.sh(), sdk.tool(.{
        .name = "hand",
        .actions = &.{.{ .name = "run", .run = Hand.run }},
    }) },
});
defer runtime.deinit();

var result = try runtime.sh.exec("hand.run 'npm test' | grep failed");
defer result.deinit();
try std.testing.expectEqualStrings("1 failed\n", result.stdout);
```

```rust
// Give scripts a tool that runs commands on a hand.
let runtime =
    Runtime::create(runtime::Create::default().tools(vec![
        runtime::sh(),
        // [!code highlight:7]
        runtime::tool("hand").action(
            "run",
            |_, command: String| async move {
                println!("{command}"); // npm test
                Ok(zembed::json!("9 passed\n1 failed\n"))
            },
        ),
    ]))?;

let result =
    runtime.sh.exec("hand.run 'npm test' | grep failed").await?;
assert_eq!(result.stdout, "1 failed\n");
```

```swift
// Give scripts a tool that runs commands on a hand.
let runtime = try await Runtime.create(
  Create(tools: [
    sh(),
    // [!code highlight:4]
    tool("hand").action("run") { _, command in
      print(command.string ?? "")  // npm test
      return "9 passed\n1 failed\n"
    },
  ]))

let result = try await runtime.sh.exec("hand.run 'npm test' | grep failed")
precondition(result.stdout == "1 failed\n")
```

The script prints `1 failed`.

**A host command needs no tool.** With `spawn`, the harness answers any command the runtime lacks, and any command listed in `hostCommands`. The script writes both as usual.

```mermaid
sequenceDiagram
  participant S as Script
  participant R as Runtime
  participant H as Harness
  participant M as Hand
  S->>R: runtime command
  R-->>S: output
  S->>R: host command
  R->>H: pending call
  H->>M: command
  M-->>H: status, output
  H->>R: resolve
  R-->>S: output
```

The shell yields a host command as `sh.command` with `argv`, `cwd`, `env` and `stdin`. [Python](#python) yields a script that imports a missing C extension as `py.command`. The harness decides what runs and where, then resolves `{ status, stdout?, stderr? }`. Under `exec`, an unknown command returns status 127.

**Example: search on a hand.** The runtime has `grep`, so the harness lists it. A command the runtime lacks, such as `npm`, needs no listing.

```ts
// Send a command the runtime has to a hand.
import { Runtime } from 'zembed'
import { sh } from 'zembed/tools'

await using runtime = await Runtime.create({ tools: [sh()] })
using script = runtime.sh.spawn('grep -r TODO src | wc -l', {
  hostCommands: ['grep'], // [!code highlight]
})

// A real harness runs `argv` on its hand.
for await (const state of script)
  for (const call of state.pending)
    if (call.type === 'tool') {
      console.log(call.input) // { argv: ['grep', …], … }
      const stdout = 'src/a.ts:TODO\nsrc/b.ts:TODO\n'
      script.resolve({ id: call.id, value: { status: 0, stdout } })
    }

if (script.result?.status === 'ok')
  console.log(script.result.value?.stdout) // 2
```

```zig
// Send a command the runtime has to a hand.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{ .tools = &.{sdk.sh()} });
defer runtime.deinit();
var script = try runtime.sh.spawn("grep -r TODO src | wc -l", .{
    .host_commands = &.{"grep"}, // [!code highlight]
});
defer script.deinit();

// A real harness runs `argv` on its hand.
while (try script.next()) |state| for (state.pending) |call| {
    // {"argv":["grep", …], …}
    std.debug.print("{s}\n", .{call.input});
    try script.resolve(.{ .id = call.id, .value =
        \\{"status":0,"stdout":"src/a.ts:TODO\nsrc/b.ts:TODO\n"}
    });
};

var result = try script.result(null);
defer result.deinit();
const expected =
    \\{"exitCode":0,"stderr":"","stdout":"2\n"}
;
std.debug.assert(std.mem.eql(u8, result.value.?, expected));
```

```rust
// Send a command the runtime has to a hand.
let runtime = Runtime::create(
    runtime::Create::default().tools(vec![runtime::sh()]),
)?;
let mut script = runtime.sh.spawn_with(
    "grep -r TODO src | wc -l",
    runtime::ScriptOptions {
        host_commands: vec!["grep".into()], // [!code highlight]
        ..runtime::ScriptOptions::default()
    },
)?;

// A real harness runs `argv` on its hand.
while let Some(state) = script.next().await? {
    for call in state.pending.clone() {
        let Call::Tool { id, input, .. } = call else {
            continue;
        };
        println!("{input}"); // {"argv":["grep", …], …}
        let stdout = "src/a.ts:TODO\nsrc/b.ts:TODO\n";
        script.resolve(
            id,
            json!({ "status": 0, "stdout": stdout }),
        )?;
    }
}

let result = script.result().ok_or("missing result")??;
let value = result.value.ok_or("missing value")?;
assert_eq!(
    value.get("stdout").and_then(Value::as_str),
    Some("2\n")
);
```

```swift
// Send a command the runtime has to a hand.
let runtime = try await Runtime.create(Create(tools: [sh()]))
let options = ScriptOptions(hostCommands: ["grep"]) // [!code highlight]
let script = try runtime.sh.spawn("grep -r TODO src | wc -l", options)

// A real harness runs `argv` on its hand.
while let state = try await script.next() {
  for case .tool(let id, _, let input, _, _) in state.pending {
    print(input.text)  // {"argv":["grep", …], …}
    _ = try script.resolve(id, [
      "status": 0, "stdout": "src/a.ts:TODO\nsrc/b.ts:TODO\n",
    ])
  }
}

let result = try script.result()!.get()
precondition(result.value?["stdout"]?.string == "2\n")
```

The hand's output feeds `wc` in the runtime, and the script prints `2`.

The script's own functions, a builtin such as `echo`, and `sh` still run in the runtime. List up to 64 commands.

**Pick by what must survive.** A [snapshot](#snapshots) can hold a `spawn` run while a hand works. An `exec` run lasts only as long as its process.

**Files move with the harness.** A hand has its own files. With a project mounted read-only in the runtime, `runtime.fs.changes()` returns the script's edits to send to the hand. `runtime.fs.apply()` merges the edits a hand sends back. [Backends](#backends) covers both.

**A checkout can serve as the hand.** The reference adapter in [`hand/checkout.zig`](https://github.com/wevm/zembed/blob/main/bindings/zig/examples/hand/checkout.zig) writes `changes` onto a git checkout of the mount's commit. After a native command, it reads the checkout back as a record for `apply`, with the pushed record as `base`. The [`checkout` example](https://github.com/wevm/zembed/blob/main/bindings/zig/examples/checkout.zig) runs a script there and merges its output.

**Choose before a script starts.** A harness can send a whole script to a hand instead. [`sh.inspect()`](#shell) reports which commands go to the harness. It takes the same `hostCommands`.

> **A hand runs with its own authority**
>
> Permissions and limits cover the runtime. The harness approves what a hand runs, and records each command it [must not repeat](#recovery).
