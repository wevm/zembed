/** Run direct utilities and a trusted byte command under separate grants. @module */
import * as Assert from 'node:assert/strict'
import { Os } from 'zembed/lite'
import { command, sh } from 'zembed/programs'

const report = command({
  name: 'report',
  run(ctx) {
    if (ctx.args[0] !== 'a | b') return { type: 'fail' }
    if (ctx.initial) return { bytes: Uint8Array.of(255, 0, 65), type: 'stdout' }
    if (ctx.count === 3) return { bytes: new TextEncoder().encode('note'), type: 'stderr' }
    return { code: 7, type: 'exit' }
  },
})

await using os = await Os.create({
  files: { '/work/list': 'b\na\n' },
  permissions: { clock: true, read: ['/work'], write: ['/work/list', '/work/saved'] },
  programs: [report, sh()],
})

// Pass bytes between commands without granting access to the shell.
const reader = os.scope({ permissions: { read: ['/work/list'] }, programs: ['cat', 'sort'] })
const input = await reader.command.exec({ args: ['list'], name: 'cat' })
const sorted = await reader.command.exec({ name: 'sort', stdin: input.stdout })

Assert.equal(new TextDecoder().decode(sorted.stdout), 'a\nb\n')

const files = os.scope({ programs: ['ls', 'mv', 'rm'] })

const moved = await files.command.exec({ args: ['list', 'saved'], name: 'mv' })
Assert.equal(moved.status, 'exited')
Assert.equal(moved.code, 0)

const entries = await files.command.exec({ name: 'ls' })
Assert.equal(new TextDecoder().decode(entries.stdout), 'saved\n')

const removed = await files.command.exec({ args: ['-f', 'saved'], name: 'rm' })
Assert.equal(removed.status, 'exited')
Assert.equal(removed.code, 0)

// Four bytes stop yes after two lines, but fit both lines from xargs.
const tools = os.scope({ limits: { ioBytes: 4096, outputBytes: 4, timerMs: 1000 } })

const yes = await tools.command.exec({ name: 'yes' })
Assert.equal(yes.status, 'limited')
Assert.equal(yes.truncated, true)
Assert.equal(new TextDecoder().decode(yes.stdout), 'y\ny\n')

const lines = await tools.command.exec({
  args: ['-n', '1', 'echo'],
  name: 'xargs',
  stdin: new TextEncoder().encode('a b'),
})

Assert.equal(lines.status, 'exited')
Assert.equal(lines.code, 0)
Assert.equal(new TextDecoder().decode(lines.stdout), 'a\nb\n')

// Even empty input cannot bypass admission of the implicit echo child.
const restricted = tools.scope({ programs: ['xargs'] })

Assert.throws(
  () => restricted.command.spawn({ args: ['-r'], name: 'xargs' }),
  (error: unknown) => error instanceof Os.HostError && error.code === 'denied',
)

for (const request of [
  { args: ['0'], code: 0, name: 'sleep' },
  { args: ['.001', 'sleep', '1'], code: 124, name: 'timeout' },
  { args: ['0', 'true'], code: 0, name: 'gtimeout' },
]) {
  const { args, code, name } = request
  const timed = await tools.command.exec({ args, name })

  Assert.equal(timed.status, 'exited')
  Assert.equal(timed.code, code)
}

process.stdout.write(yes.stdout)
process.stdout.write(lines.stdout)

// The command receives the pipe as part of one literal argument.
const view = os.scope({ limits: { fuel: 3 }, programs: ['report'] })

const job = view.command.spawn({ args: ['a | b'], name: 'report' })
const result = await job.wait()
if (result.status !== 'exited') throw new Error(result.status)

Assert.equal(result.fuel, 3)
Assert.deepEqual(result.stdout, Uint8Array.of(255, 0, 65))

const note = new TextDecoder().decode(result.stderr)
console.log(`${result.stdout.length} bytes, stderr: ${note}, exit: ${result.code}`)
