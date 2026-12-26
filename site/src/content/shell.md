# Shell

The shell runs bash scripts on the runtime's [private files](#files) with its own parser and utilities.

```mermaid
flowchart LR
  script["Script"] --> parser["Parser"]
  parser --> utils["Utilities<br/>grep, jq, python3"]
  parser --> tools["Tools<br/>market.price"]
  parser --> curl["curl"]
  utils --> files["Private files"]
  curl --> net["Network"]
  parser -->|"other commands"| harness["Harness"]
```

Register it with `sh()`. A script runs as `sh -c SCRIPT` runs in bash 5.3 and returns its exit code, stdout and stderr. The shell implements bash's grammar and builtins, and utilities such as `grep`, `sed`, `awk`, `jq`, `find`, `rg` and `git`. With [Python](#python) installed, `python3` runs in the same runtime.

**Example: count the errors in a log.** The pipeline keeps the error lines, sorts them into a file and counts them.

```ts
// Run a pipeline on the private files.
import { Runtime } from 'zembed'
import { sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [sh()],
})

// [!code highlight:3]
const result = await runtime.sh.exec(
  'grep ERROR app.log | sort > errors.txt; wc -l < errors.txt',
)
console.log(result) // { exitCode: 0, stderr: '', stdout: '2\n' }
```

```zig
// Run a pipeline on the private files.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/app.log",
        .data = "ok\nERROR disk\nok\nERROR net\n",
    }},
    .tools = &.{sdk.sh()},
});
defer runtime.deinit();

// [!code highlight:3]
var result = try runtime.sh.exec(
    "grep ERROR app.log | sort > errors.txt; wc -l < errors.txt",
);
defer result.deinit();
std.debug.print("{s}", .{result.stdout}); // 2
```

```rust
// Run a pipeline on the private files.
let runtime = Runtime::create(
    runtime::Create::default().tools(vec![runtime::sh()]).files(
        vec![(
            "/work/app.log".into(),
            b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
        )],
    ),
)?;

// [!code highlight:4]
let result = runtime.sh.exec(
    "grep ERROR app.log | sort > errors.txt; wc -l < errors.txt",
).await?;
assert_eq!(result.stdout, "2\n");
```

```swift
// Run a pipeline on the private files.
let runtime = try await Runtime.create(
  Create(tools: [sh()], files: [
    ("/work/app.log", Array("ok\nERROR disk\nok\nERROR net\n".utf8))
  ]))

// [!code highlight:2]
let result = try await runtime.sh.exec(
  "grep ERROR app.log | sort > errors.txt; wc -l < errors.txt")
precondition(result.stdout == "2\n")
```

The script prints `2` and writes `errors.txt`, which `runtime.fs` and later runs read.

**Call tools.** A [custom tool](#custom-tools) is a command named after its action, such as `market.price tea`. It takes one argument, read as JSON, or as text when it is not JSON. Text prints as is, and any other result prints as JSON. A failed call prints its message and returns status 1.

**Fetch.** With a [network](#network) tool, `curl` sends GET requests to the granted hosts. It takes `-f`, `-s`, `-S`, `-L` and `-o`, and refuses other options with status 2.

**Unknown commands.** `sh.exec()` prints `command not found` and returns status 127. A [manual cell](#manual) from `sh.spawn()` yields `sh.command` with `argv`, `cwd`, `env` and `stdin`. `hostCommands` also sends [listed commands](#hands) that the runtime has, such as `grep`. The harness resolves `{ status, stdout?, stderr? }`, which pipes and redirects consume as command output.

**Inspect before running.** `sh.inspect()` parses a script and runs nothing. Each command reports its `kind`: `builtin`, `function`, `utility`, `tool`, `unknown` or `dynamic`. `runnable` holds when every command can run here. With the `hostCommands` of a run, each listed command reports `unknown`.

**Example: decide where a script runs.** No utility of the runtime provides `deploy`.

```ts
// Inspect a script before it runs.
import { Runtime } from 'zembed'
import { fs, sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [fs(), sh()],
})

// [!code highlight:3]
const report = await runtime.sh.inspect(
  'grep -c ERROR app.log && deploy --env prod',
)
const kinds = report.commands.map((command) => command.kind)
console.log(kinds, report.runnable) // [ 'utility', 'unknown' ] false
```

```zig
// Inspect a script before it runs.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/app.log",
        .data = "ok\nERROR disk\nok\nERROR net\n",
    }},
    .tools = &.{ sdk.fs(.{}), sdk.sh() },
});
defer runtime.deinit();

// [!code highlight:4]
var inspection = try runtime.sh.inspect(
    "grep -c ERROR app.log && deploy --env prod",
    .{},
);
defer inspection.deinit();
const report = inspection.report;
for (report.commands) |command|
    std.debug.print("{t} ", .{command.kind}); // utility unknown
std.debug.print("{}\n", .{report.runnable()}); // false
```

```rust
// Inspect a script before it runs.
let runtime = Runtime::create(
    runtime::Create::default()
        .tools(vec![runtime::fs(), runtime::sh()])
        .files(vec![(
            "/work/app.log".into(),
            b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
        )]),
)?;

// [!code highlight:3]
let report = runtime
    .sh
    .inspect("grep -c ERROR app.log && deploy --env prod")?;
let kinds: Vec<_> =
    report.commands.iter().map(|c| c.kind).collect();
let expected =
    [runtime::CommandKind::Utility, runtime::CommandKind::Unknown];
assert_eq!(kinds, expected);
assert!(!report.runnable);
```

```swift
// Inspect a script before it runs.
let runtime = try await Runtime.create(
  Create(tools: [fs(), sh()], files: [
    ("/work/app.log", Array("ok\nERROR disk\nok\nERROR net\n".utf8))
  ]))

// [!code highlight:2]
let report = try runtime.sh.inspect(
  "grep -c ERROR app.log && deploy --env prod")
precondition(report.commands.map(\.kind) == [.utility, .unknown])
precondition(!report.runnable)
```

The kinds are `utility` and `unknown`, and `runnable` is false, so the harness sends the whole script elsewhere.

**Grants and limits.** A script uses the grants, `cwd`, `env`, fuel and memory of its view. Without `fs` it names no file, and a path outside the grants fails with `Permission denied`. A script that spends its fuel or memory fails with `limit`.

**Pipes stream.** A pipe holds up to an eighth of the view's memory, and a writer parks at 64 KiB. A reader that needs only a prefix, such as `head`, stops the writer. A reader that waits for the end fails at the memory bound, so a stream never ends early.

**Git stays local.** `git push` reaches only a repository on the volume.

**Conformance.** The [conformance score](https://github.com/wevm/zembed/blob/main/tests/shell/score.md) counts the Oils, brush and psh cases whose output matches bash 5.3.

> **Host programs**
>
> The runtime starts none. The harness can run an unknown command on a [hand](#hands) and answer the script.
