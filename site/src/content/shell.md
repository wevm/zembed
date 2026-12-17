# Shell

The shell runs scripts on the sandbox's [private files](#files) with its own parser and utilities. No command ever reaches a host program.

Register it with `sh()` from `zembed/tools`. Zig passes `sdk.sh()`, Rust passes `sandbox::sh()`, and Swift passes `sh()`. The tool installs the namespace `sh` and adds `sh` to `capabilities.languages`. Scripts are a host feature: a JavaScript guest cannot reach `sandbox.sh`.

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

**Failures follow bash.** A command fails as it fails in bash. An unknown command such as `cargo` prints `sh: line 1: cargo: command not found` and exits 127, and an open quote ends the script with status 2. A path outside the view's grants fails with `Permission denied`, and the script goes on.

**Grants and limits.** A script uses the grants of the view that runs it. `fs` in the view's [tools](#scopes) grants it the view's file roots, and without `fs` a script keeps its utilities but names no file. A view without `sh` refuses every script with `denied`.

Each script charges the view's fuel and holds at most the view's memory, half of it as scratch.

The shell needs a sandbox without a [store](#persistence). Creating one with both fails with `unsupported`.

> **No host programs**
>
> Every command is a builtin or one of the shell's own utilities, so a script never starts a process on the host.
