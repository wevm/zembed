# Commands and jobs

Register a trusted handler to run a command by name. The machine passes literal arguments.
It never searches the host’s `PATH`, starts a shell or imports environment variables.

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

The example prints `3 bytes, stderr: note, exit: 7`. The pipe character stays in one argument.
Only an `exited` result carries a code. A nonzero exit still preserves both streams.

## Choose when to run

`spawn` checks admission and copies finite input. `wait` drives execution. `cancel` stops the
tree between polls. Both return the same terminal result. `exec` combines `spawn` and `wait`.
Omitted stdin means EOF.

Zig and Rust callers drive jobs synchronously. Zig callers release jobs before the owner and
release owned `exec` receipts with `deinit`. Rust jobs borrow their command view. TypeScript
waits asynchronously and releases the scheduler handle after settlement.

## Connect programs

Return a `pipeline` action with a `commands` array of names and arguments. The kernel checks
every stage against the view before the first stage runs. Each stage shares the job’s fuel,
byte limit and scratch files. The parent resumes with the last stage’s code.

A `read` action requests up to `size` bytes. Inspect `input` and `eof` on the next poll.
After `stdout`, advance by `count`, then offer the suffix. A full pipe parks only its writer.
If the reader closes, `broken` signals that the writer must stop.

The default pipe holds 4,096 bytes. Each stream retains its first 65,536 bytes. Further output
sets `truncated` and still consumes the shared I/O allowance. The default allowance is 64 MiB.
A job reserves 5 MiB of its memory limit for up to 16 process slots and the driver.

## Keep authority in the host

Registration grants a name. It supplies no host directory, network transport, environment or
external executor. `permissions: {}` denies even scratch access. An explicit scratch grant lists
`/tmp` under `read` or `write`. A narrower view cannot undo a denial.

The `file` action accepts `/tmp/name` for up to eight job-local files of 65,536 bytes each.
Use increasing request IDs within a process. The next poll receives `reply`. The SDK denies
other paths, including paths on the owner’s private volume.

Handlers run in the host. Only install trusted code that returns promptly. A callback can use
resources it captures independently of the kernel. Check explicit grants before any such effect.
Do not pass credentials or privileged callbacks to a less trusted program.

The kernel cannot interrupt a blocking callback. Isolate work that requires hard deadlines.
For live writes, keep a separate receipt keyed by effect and owner. An `uncertain` outcome
requires reconciliation with that receipt. Never restart the command to obtain a missing reply.
