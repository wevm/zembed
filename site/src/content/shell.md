# Shell

The shell runs scripts on the sandbox's [private files](#files) with its own parser and utilities. The shell never starts a host program.

Register it with `sh()` from `zembed/tools`. Zig passes `sdk.sh()`, Rust passes `sandbox::sh()`, and Swift passes `sh()`. The tool installs the namespace `sh` and adds `sh` to `capabilities.languages`.

**Choose who handles unknown commands.** `sh.exec()` returns status 127. A [manual cell](#manual) from `sh.spawn()` checks each command when it runs. The loop runs registered actions and yields `sh.command` for the rest. A skipped branch requests nothing.

The request holds `argv`, `cwd`, exported `env` and `stdin`. Authorize the operation before forwarding any data. Resolve with `{ status, stdout?, stderr? }` and an integer status from 0 to 255. Rejection writes the message to stderr and returns 127.

With `2>&1`, the shell writes the reply's stderr before stdout. To preserve interleaved output, merge the streams at the runner and return the bytes as one stdout string.

Pipes, redirects, substitutions and `||` consume the reply as command output and status. With `python()` installed, `python -c` runs in the sandbox.

A JavaScript guest starts a script with `tools.sh.exec(source)`. In a fresh run it runs as `sh.exec()` does, and in a manual cell it yields unknown commands to `next()`.

**Example: count the errors in a log.** The pipeline keeps the error lines of a log, sorts them into a file and counts them.

```ts
// Run a pipeline on the private files.
import { Sandbox } from 'zembed'
import { sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [sh()],
})

// [!code highlight:3]
const result = await sandbox.sh.exec(
  'grep ERROR app.log | sort > errors.txt; wc -l < errors.txt',
)
console.log(result) // { exitCode: 0, stderr: '', stdout: '2\n' }
```

```zig
// Run a pipeline on the private files.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/app.log",
        .data = "ok\nERROR disk\nok\nERROR net\n",
    }},
    .tools = &.{sdk.sh()},
});
defer sandbox.deinit();

// [!code highlight:3]
var result = try sandbox.sh.exec(
    "grep ERROR app.log | sort > errors.txt; wc -l < errors.txt",
);
defer result.deinit();
std.debug.print("{s}", .{result.stdout}); // 2
```

```rust
// Run a pipeline on the private files.
let sandbox = Sandbox::create(
    sandbox::Create::default().tools(vec![sandbox::sh()]).files(
        vec![(
            "/work/app.log".into(),
            b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
        )],
    ),
)?;

// [!code highlight:4]
let result = sandbox.sh.exec(
    "grep ERROR app.log | sort > errors.txt; wc -l < errors.txt",
).await?;
assert_eq!(result.stdout, "2\n");
```

```swift
// Run a pipeline on the private files.
let sandbox = try await Sandbox.create(
  Create(tools: [sh()], files: [
    ("/work/app.log", Array("ok\nERROR disk\nok\nERROR net\n".utf8))
  ]))

// [!code highlight:2]
let result = try await sandbox.sh.exec(
  "grep ERROR app.log | sort > errors.txt; wc -l < errors.txt")
precondition(result.stdout == "2\n")
```

The script writes `errors.txt` on the private volume, so `sandbox.fs` and later runs read it.

**What a script can do.** A script runs as `sh -c SCRIPT` runs in bash 5.3 and returns its exit code, stdout and stderr. TypeScript and Rust decode both streams as UTF-8 and replace invalid bytes. Zig returns the bytes.

The shell implements bash's grammar, expansions, builtins and options, and utilities such as `sort`, `grep`, `sed`, `awk`, `jq`, `find`, `diff`, `rg` and `fd`. The [conformance score](https://github.com/wevm/zembed/blob/main/tests/shell/score.md) counts the cases of the Oils, brush and psh corpora whose output matches bash 5.3.

The shell's `git` writes a real `.git` directory whose object names match git's. It serves the commands agents run, such as `status`, `diff`, `log`, `commit`, and `push` to a repository on the volume.

**Failures follow bash.** In `sh.exec()`, `cargo` prints `sh: line 1: cargo: command not found` and exits 127. An open quote ends the script with status 2. A path outside the view's grants fails with `Permission denied`, and the script goes on.

**Inspect a script before it runs.** `sh.inspect()` parses a script with the shell's own parser and runs nothing. A harness reads the report to run the whole script here or send it to another machine, so no script starts here and then runs again elsewhere.

Each command reports its `kind`: `builtin`, `function`, `utility`, a registered `tool`, `unknown` for one the host would receive, or `dynamic` when only a run can tell. A `dynamic` command names its `reason`, such as `eval`, `expansion` or `alias`. A utility reports whether it takes its `options`, and each redirection and URL reports whether the view's grants allow it. `runnable` holds when every command can run here.

The verdicts follow `sh.spawn()`. With `python()` installed, its host runs `python -c` and `python3 -c` in the sandbox, so they report as utilities. Pass `{ exec: true }` for the verdicts of `sh.exec()`, whose host answers no command. A tool or `python -c` is `unknown` there, since it exits with status 127.

**Example: decide where a script runs.** Watch `deploy`, which no utility of the sandbox provides.

```ts
// Inspect a script before it runs.
import { Sandbox } from 'zembed'
import { fs, sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [fs(), sh()],
})

// [!code highlight:3]
const report = await sandbox.sh.inspect(
  'grep -c ERROR app.log && deploy --env prod',
)
const kinds = report.commands.map((command) => command.kind)
console.log(kinds, report.runnable) // [ 'utility', 'unknown' ] false
```

```zig
// Inspect a script before it runs.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/app.log",
        .data = "ok\nERROR disk\nok\nERROR net\n",
    }},
    .tools = &.{ sdk.fs(.{}), sdk.sh() },
});
defer sandbox.deinit();

// [!code highlight:3]
var inspection = try sandbox.sh.inspect(
    "grep -c ERROR app.log && deploy --env prod",
);
defer inspection.deinit();
const report = inspection.report;
for (report.commands) |command|
    std.debug.print("{t} ", .{command.kind}); // utility unknown
std.debug.print("{}\n", .{report.runnable()}); // false
```

```rust
// Inspect a script before it runs.
let sandbox = Sandbox::create(
    sandbox::Create::default()
        .tools(vec![sandbox::fs(), sandbox::sh()])
        .files(vec![(
            "/work/app.log".into(),
            b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
        )]),
)?;

// [!code highlight:3]
let report = sandbox
    .sh
    .inspect("grep -c ERROR app.log && deploy --env prod")?;
let kinds: Vec<_> =
    report.commands.iter().map(|c| c.kind).collect();
let expected =
    [sandbox::CommandKind::Utility, sandbox::CommandKind::Unknown];
assert_eq!(kinds, expected);
assert!(!report.runnable);
```

```swift
// Inspect a script before it runs.
let sandbox = try await Sandbox.create(
  Create(tools: [fs(), sh()], files: [
    ("/work/app.log", Array("ok\nERROR disk\nok\nERROR net\n".utf8))
  ]))

// [!code highlight:2]
let report = try sandbox.sh.inspect(
  "grep -c ERROR app.log && deploy --env prod")
precondition(report.commands.map(\.kind) == [.utility, .unknown])
precondition(!report.runnable)
```

The report lists both commands, and `runnable` is false, so the harness sends the whole script to a machine with `deploy`.

**Known conservative cases.** Inspection reports `dynamic` or leaves a verdict out where execution could still run the command here:

- After `cp`, `mv`, `git`, `awk`, `sed`, `mktemp` or `python -c`, an unknown name is `dynamic` with reason `files`. These commands can create a file the name resolves to, since `PATH` ends in `.`.
- A script with `eval` anywhere leaves every command in a function body `dynamic`, since the body may run after it.
- Builtins report no `options` verdict.

**Grants and limits.** A script uses the grants of the view that runs it. `fs` in the view's [tools](#scopes) grants it the view's file roots, and without `fs` a script keeps its utilities but names no file. A view without `sh` refuses every script with `denied`.

Each script charges the view's fuel and holds at most the view's memory, half of it as scratch. A script that spends its fuel or memory fails, and `sh.exec()` reports `limit` as a host error. A guest's `tools.sh.exec()` runs under the grants, variables and limits of the guest's view and cannot widen them. Its promise rejects with `Limit` at a bound.

**Variables and directory.** Every command, subshell and nested shell starts in the view's `cwd` and sees the view's `env` variables as exported ones. A scope that keeps fewer variables exports fewer. Python reads the same variables from `os.environ`.

**Redirections.** Each redirection checks the view's grants when it opens its file. A link, a descriptor from `exec 3>` or `>&3`, a here-document and a process substitution all meet the same check, and a refusal prints `Permission denied`.

**Pipes.** A pipe holds up to an eighth of the view's memory. A loop, another compound stage, `seq`, `yes` or `cat` runs as a process and parks once its pipe holds 64 KiB. `wc`, `head` and `grep` read standard input as it arrives, so `seq 1 3000000 | wc -l` streams. `tail` keeps only its last lines or bytes in the pipe. `sort`, `tac`, `uniq -c` and other utilities read their whole input first.

A reader that needs only a prefix, such as `head -n 2` or `read`, stops the writer as SIGPIPE does. A reader that waits for the end fails the script at its memory bound, so a stream never ends early. `seq -f %01023g 1 2049 | sort | wc -l` fails under 16 MiB of memory, and 2,048 lines pass.

**Files and network.** A write past the volume's 16 MiB file cap fails with `File too large`, and the script goes on. No utility reaches the network, whatever `permissions.net` allows. `git push` reaches only a repository on the volume and fails a URL remote with status 128, as git without its remote helpers does. `curl` is not a command.

**On a store.** With a [store](#persistence), a script's edits commit in one swap before its result or wait reaches the host. A new owner reads them without a checkpoint, and a takeover fails the old owner's next script with `ownership-lost`.

> **No host programs**
>
> An unknown command can request a reply. Only the harness can decide to run a host process.
