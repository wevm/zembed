# Shell

The shell runs scripts on the sandbox's [private files](#files) with its own parser and utilities. No command ever reaches a host program.

Register it with `sh()` from `zembed/tools`. Zig passes `sdk.sh()`, and Rust passes `sandbox::sh()`. The tool installs the namespace `sh` and adds `sh` to `capabilities.languages`. Scripts are a host feature: a JavaScript guest cannot reach `sandbox.sh`.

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
)?;
assert_eq!(result.stdout, "2\n");
```

The script writes `errors.txt` on the private volume, so `sandbox.fs` and later runs read it.

**What a script can do.** A script runs to its end and returns its exit code, stdout and stderr. TypeScript and Rust decode both streams as UTF-8 and replace invalid bytes. Zig returns the bytes.

|Feature|Support|
|---|---|
|Lists|`;`, `&&`, `\|\|`, `exit` and `:`|
|Pipelines|Up to 15 stages with bounded pipes|
|Redirection|`<`, `>`, `>>`, `2>`, `2>>` and `2>&1`|
|Words|Single and double quotes, and `$?`, `$name` and `${name}` in `printf` arguments|
|Files|`cat`, `cp`, `ls`, `mv`, `rm -f`, `touch` and `truncate -s 0`|
|Streams|`sort`, `uniq`, `wc`, `head`, `tail`, `cut`, `tr`, `rev`, `tac`, `nl`, `paste`, `fold`, `column` and more|
|Selection|`grep`, `sed`, `awk` and `jq`|
|Binary data|`base64`, `xxd`, `od`, `gzip`, `gunzip` and the `sha*sum` family|

**Refusals come before the first command.** The shell parses the whole script and checks it before any command runs.

|Script|Refusal|
|---|---|
|A command the shell does not provide, such as `cargo`|`unsupported`|
|A command named by path, such as `/bin/ls`|`unsupported`|
|An unsupported option or syntax form|`unsupported`|
|A literal path outside the view's grants|`denied`|
|Malformed source, such as an open quote|`syntax`|

A refusal leaves every file unchanged, so `printf A >> log; cargo build` never appends. Zig returns `error.Unsupported`, `error.Denied` or `error.Syntax`, and Rust returns the matching `HostError`. A file operation that fails at run time, such as `cat` on a missing file, ends the script with its error.

**Grants and limits.** A script uses the grants of the view that runs it. `fs` in the view's [tools](#scopes) grants it the view's file roots, and without `fs` a script keeps its utilities but names no file. A view without `sh` refuses every script with `denied`.

Each script charges the view's fuel and reserves at most 8 MiB of its memory.

The shell needs a sandbox without a [store](#persistence). Creating one with both fails with `unsupported`.

> **No host programs**
>
> Every command is a builtin or one of the shell's own utilities, so a script never starts a process on the host.
