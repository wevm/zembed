# Commands and jobs

Register a trusted handler to run a command by name. The machine passes literal arguments.
It never searches the host’s `PATH`, starts a shell or imports environment variables.

**Example: report a diagnostic alongside binary output.**

```js
// Send three binary bytes and a separate diagnostic.
import { Os } from 'zembed/lite'
import { command } from 'zembed/programs'

const report = command({
  name: 'report',
  run(ctx) {
    if (ctx.args[0] !== 'a | b') return { type: 'fail' }
    if (ctx.initial) return { bytes: Uint8Array.of(255, 0, 65), type: 'stdout' }
    if (ctx.count === 3) return { bytes: new TextEncoder().encode('note'), type: 'stderr' }
    return { code: 7, type: 'exit' }
  },
})

await using os = await Os.create({ programs: [report] })
const view = os.scope({ limits: { fuel: 3 }, programs: ['report'] })

const job = view.command.spawn({ args: ['a | b'], name: 'report' })
const result = await job.wait()
if (result.status !== 'exited') throw new Error(result.status)

const note = new TextDecoder().decode(result.stderr)
console.log(`${result.stdout.length} bytes, stderr: ${note}, exit: ${result.code}`)
```

```zig
// Emit one action per poll under a three-unit fuel limit.
const Report = struct {
    fn run(ctx: *sdk.kernel.Context) sdk.kernel.Action {
        if (ctx.args.len != 1 or !std.mem.eql(u8, ctx.args[0], "a | b")) return .fail;
        if (ctx.initial) return .{ .stdout = "\xff\x00A" };
        if (ctx.count == 3) return .{ .stderr = "note" };
        return .{ .exit = 7 };
    }
};

var os = try sdk.Os.createLite(init.gpa, init.io, .{
    .programs = &.{sdk.command(.{ .name = "report", .run = Report.run })},
});
defer os.deinit();
const view = try os.scope(.{ .limits = .{ .fuel = 3 }, .programs = &.{"report"} });

const job = try view.command.spawn(.{ .name = "report", .args = &.{"a | b"} });
defer job.deinit();
const result = job.wait();

std.debug.print("{d} bytes, stderr: {s}, exit: {d}\n", .{
    result.stdout.len, result.stderr, result.code orelse return error.Unexpected,
});
```

```rust
// Pass the pipe character as part of one argument.
use zembed::{Os, os::{self, jobs::{Action, Options, Status}}};

let report = os::command("report", |ctx| {
    assert_eq!(ctx.args, ["a | b"]);
    if ctx.initial {
        Action::Stdout(vec![0xff, 0, 0x41])
    } else if ctx.count == 3 {
        Action::Stderr(b"note".to_vec())
    } else {
        Action::Exit(7)
    }
});

let os = Os::create_lite(os::Create::default().programs(vec![report]))?;
let view = os.scope(os::Scope {
    programs: Some(vec!["report".into()]),
    ..os::Scope::default().fuel(3)
})?;

let mut job = view.command.spawn(Options {
    name: "report",
    args: &["a | b"],
    ..Options::default()
})?;
let result = job.wait()?;
let Status::Exited(code) = result.status else {
    return Err("command failed".into());
};

let note = String::from_utf8_lossy(&result.stderr);
println!("{} bytes, stderr: {note}, exit: {code}", result.stdout.len());
```

The example prints `3 bytes, stderr: note, exit: 7`. The pipe character stays in one argument.
Only an `exited` result carries a code. A nonzero exit still preserves both streams.

### Run a utility without a script

`sh()` installs the [direct utilities](#utilities) alongside the [shell](#shell). Check `capabilities.commands`
for the names in a view. A scope can retain `cat` and `sort` without granting `sh` or `fs`.

**Example: sort a private file.**

```js
// Sort a private file without exposing the filesystem namespace.
import { Os } from 'zembed/lite'
import { sh } from 'zembed/programs'

await using os = await Os.create({ files: { '/work/list': 'b\na\n' }, programs: [sh()] })
const reader = os.scope({ permissions: { read: ['/work/list'] }, programs: ['cat', 'sort'] })

const input = await reader.command.exec({ args: ['list'], name: 'cat' })
const sorted = await reader.command.exec({ name: 'sort', stdin: input.stdout })
if (new TextDecoder().decode(sorted.stdout) !== 'a\nb\n') throw new Error('unexpected order')
```

```zig
// Pass the bytes from cat directly to sort.
var os = try sdk.Os.createLite(init.gpa, init.io, .{
    .programs = &.{sdk.sh()},
    .files = &.{.{ .path = "/work/list", .data = "b\na\n" }},
});
defer os.deinit();
const reader = try os.scope(.{
    .permissions = .{ .read = &.{"/work/list"} },
    .programs = &.{ "cat", "sort" },
});

var input = try reader.command.exec(.{ .name = "cat", .args = &.{"list"} });
defer input.deinit();
var sorted = try reader.command.exec(.{ .name = "sort", .stdin = input.stdout });
defer sorted.deinit();
try std.testing.expectEqualStrings("a\nb\n", sorted.stdout);
```

```rust
// Grant the two commands read access to one file.
use zembed::{Os, os::{self, files::Permissions, jobs::Options}};

let os = Os::create_lite(os::Create::default()
    .programs(vec![os::sh()])
    .files(vec![("/work/list".into(), b"b\na\n".to_vec())]))?;
let reader = os.scope(os::Scope {
    permissions: Some(Permissions {
        read: vec!["/work/list".into()], ..Permissions::default()
    }),
    programs: Some(vec!["cat".into(), "sort".into()]),
    ..os::Scope::default()
})?;

let input = reader.command.exec(Options {
    name: "cat",
    args: &["list"],
    ..Options::default()
})?;
let sorted = reader.command.exec(Options {
    name: "sort",
    stdin: &input.stdout,
    ..Options::default()
})?;
assert_eq!(sorted.stdout, b"a\nb\n");
```

`sort` returns `a\nb\n` on stdout. Neither command changes the file.

Direct `cat` accepts stdin or one path. Filters such as `sort` accept one optional input path.
`tee` and `sponge` require one destination. Add `-a` to append. The driver checks the whole
pipeline before the first stage runs.

`cat` streams stdin. File operands and other filters use a 16 KiB input buffer. A larger file
up to 64 KiB exits with code 125. A larger read exceeds the job reply limit and returns `limited`.

### Bound output and child commands

`yes` repeats `y` or its arguments joined by spaces. Each line includes a newline and must fit
in 8,192 bytes. A closed pipe ends `yes` with code 1.

For direct capture, set `limits.ioBytes` (`io_bytes` in Zig and Rust). When `yes` exhausts
the I/O allowance, the job returns `limited`. The output retention limit alone does not stop it.

`xargs` reads up to 16 KiB and splits on spaces, tabs and newlines. It rejects quotes,
backslashes and NUL bytes in this mode. Use `-0` for literal NUL-separated arguments.
`-n` accepts 1 to 128 items per batch. Fixed arguments count toward the 128-argument limit.

The view must grant both `xargs` and its built-in child: `echo` by default, `true` or `false`.
`-r` skips the child on empty input. Even then, `spawn` checks the child before reading stdin.
A host callback with the same name cannot replace the built-in child.

### Set a deadline

`permissions.clock` defaults to `false`. `sleep 0` needs no clock. Positive sleeps and both
`timeout` and `gtimeout` require the grant. The wrappers run only at the job root and require
their own built-in child in the view: `sleep`, `true` or `false`.

`limits.timerMs` (`timer_ms` in Zig and Rust) caps the job’s monotonic timer in milliseconds.
The default and maximum are 86,400,000 ms. A scope can lower the ceiling to zero but cannot
raise it or add clock access.

A positive timeout must fit under the ceiling and caps the child’s sleep. Expiry returns 124.
A zero timeout disables the wrapper deadline, not the ceiling. In that case the full sleep
must fit. Without expiry, the wrapper returns the child’s exit code.

**Example: stop a one-second sleep after one millisecond.**

```js
// The timeout argument uses seconds.
import { Os } from 'zembed/lite'
import { sh } from 'zembed/programs'

await using os = await Os.create({
  limits: { timerMs: 1000 },
  permissions: { clock: true },
  programs: [sh()],
})

const result = await os.command.exec({ args: ['.001', 'sleep', '1'], name: 'timeout' })
if (result.status !== 'exited' || result.code !== 124) throw new Error('expected timeout')
```

```zig
// Grant a monotonic timer to direct commands.
var os = try sdk.Os.createLite(init.gpa, init.io, .{
    .programs = &.{sdk.sh()},
    .permissions = .{ .clock = true },
    .limits = .{ .timer_ms = 1000 },
});
defer os.deinit();

var expired = try os.command.exec(.{ .name = "timeout", .args = &.{ ".001", "sleep", "1" } });
defer expired.deinit();
try std.testing.expect(expired.code == 124);
```

```rust
// Grant a monotonic timer to direct commands.
use zembed::{Os, os::{self, files::Permissions, jobs::{Options, Status}}};

let os = Os::create_lite(os::Create {
    programs: vec![os::sh()],
    permissions: Some(Permissions { clock: true, ..Permissions::default() }),
    limits: os::Limits { timer_ms: Some(1000), ..os::Limits::default() },
    ..os::Create::default()
})?;

let expired = os.command.exec(Options {
    name: "timeout",
    args: &[".001", "sleep", "1"],
    ..Options::default()
})?;
assert_eq!(expired.status, Status::Exited(124));
```

`timeout` exits with code `124` and writes nothing to either stream.

### Choose when to run

`spawn` checks admission and copies finite input. `wait` drives execution. `cancel` stops the
tree between polls. Both return the same terminal result. `exec` combines `spawn` and `wait`.
Omitted stdin means EOF.

Rust uses `exec_async` or `wait_async` for [network jobs](#network). Zig callers release jobs before the owner and
release owned `exec` receipts with `deinit`. Rust jobs borrow their command view. TypeScript
waits asynchronously and releases the scheduler handle after settlement.

### Connect programs

Return a `pipeline` action with a `commands` array of names and arguments. The kernel checks
every stage against the view before the first stage runs. Each stage shares the job’s fuel,
byte limit and scratch files. The parent resumes with the last stage’s code.

A `read` action requests up to `size` bytes. Inspect `input` and `eof` on the next poll.
After `stdout`, advance by `count`, then offer the suffix. A full pipe parks only its writer.
If the reader closes, `broken` signals that the writer must stop.

The default pipe holds 4,096 bytes. Each stream retains its first 65,536 bytes. Further output
sets `truncated` and still consumes the shared I/O allowance. The default allowance is 64 MiB.
A job reserves 5 MiB of its memory limit for up to 16 process slots and the driver.

### Keep authority in the host

Registration grants a name. It supplies no host directory, network transport, environment or
external executor. `permissions: {}` denies even scratch access. An explicit scratch grant lists
`/tmp` under `read` or `write`. A narrower view cannot undo a denial.

The `file` action accepts `/tmp/name` for up to eight job-local files of 65,536 bytes each.
Use increasing request IDs within a process. The next poll receives `reply`. Host callbacks
cannot use this action to access the owner's private volume.

Tag 1 utilities resolve relative paths against the view's working directory. File operands reach only [private `/work` files](#files), subject to the view's grants. They cannot reach scratch files or [live `/w` mounts](#mounts).

Tag 4 network jobs require live destination grants, a transport and a host journal. Neither a program name nor a file grant authorizes a send.

Handlers run in the host. Only install trusted code that returns promptly. A callback can use
resources it captures independently of the kernel. Check explicit grants before any such effect.
Do not pass credentials or privileged callbacks to a less trusted program.

The kernel cannot interrupt a blocking callback. Isolate work that requires hard deadlines.
For live writes, keep a separate receipt keyed by effect and owner. An `uncertain` outcome
requires reconciliation with that receipt. Never restart the command to obtain a missing reply.

> **Choose recovery before admission.**
>
> [Durable jobs](#durable-jobs) require a portable checkpoint. Live timers cannot cross a restart.
