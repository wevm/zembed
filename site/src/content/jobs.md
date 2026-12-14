# Commands and jobs

Register a trusted handler to run a command by name. The machine passes literal arguments.
It never searches the host’s `PATH`, starts a shell or imports environment variables.

**Example: report a diagnostic alongside binary output.**

```ts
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

The example prints `3 bytes, stderr: note, exit: 7`. The pipe character stays in one argument.
Only an `exited` result carries a code. A nonzero exit still preserves both streams.

**Example: run a utility without a script.**

`sh()` installs 37 direct [utility names](#utilities) alongside the [shell](#shell). Check `capabilities.commands`
for the names in a view. A scope can retain `cat` and `sort` without granting `sh` or `fs`.

```ts
// Sort a private file without exposing the filesystem namespace.
import { Os } from 'zembed/lite'
import { sh } from 'zembed/programs'

await using os = await Os.create({ files: { '/work/list': 'b\na\n' }, programs: [sh()] })
const reader = os.scope({ permissions: { read: ['/work/list'] }, programs: ['cat', 'sort'] })
const input = await reader.command.exec({ args: ['list'], name: 'cat' })
const sorted = await reader.command.exec({ name: 'sort', stdin: input.stdout })
if (new TextDecoder().decode(sorted.stdout) !== 'a\nb\n') throw new Error('unexpected order')
```

Direct `cat` accepts stdin or one path. Filters such as `sort` accept one optional input path.
`tee` and `sponge` require one destination. Add `-a` to append. The driver checks the whole
pipeline before the first stage runs.

`cat` streams stdin. File operands and other filters use a 16 KiB input buffer. A larger file
up to 64 KiB exits with code 125. A larger read exceeds the job reply limit and returns `limited`.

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
> Only [durable jobs](#durable-jobs) can resume a finite `cat` or two-`cat` pipeline from a portable job checkpoint.
