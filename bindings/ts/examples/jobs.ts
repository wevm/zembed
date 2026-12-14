/** Run direct utilities and a trusted byte command under separate grants. @module */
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

await using os = await Os.create({ files: { '/work/list': 'b\na\n' }, programs: [report, sh()] })
const reader = os.scope({ permissions: { read: ['/work/list'] }, programs: ['cat', 'sort'] })
const input = await reader.command.exec({ args: ['list'], name: 'cat' })
const sorted = await reader.command.exec({ name: 'sort', stdin: input.stdout })
if (new TextDecoder().decode(sorted.stdout) !== 'a\nb\n') throw new Error('unexpected order')

const view = os.scope({ limits: { fuel: 3 }, programs: ['report'] })
const job = view.command.spawn({ args: ['a | b'], name: 'report' })
const result = await job.wait()
if (result.status !== 'exited') throw new Error(result.status)
if (result.fuel !== 3 || result.stdout.join(',') !== '255,0,65') throw new Error('unexpected reply')
const note = new TextDecoder().decode(result.stderr)
console.log(`${result.stdout.length} bytes, stderr: ${note}, exit: ${result.code}`)
