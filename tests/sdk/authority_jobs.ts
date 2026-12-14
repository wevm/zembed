/** Check authority across a pipeline and the boundary between jobs. @module */
import * as assert from 'node:assert/strict'
import { Os } from '../../bindings/ts/dist/lite/index.js'
import { command } from '../../bindings/ts/dist/programs/index.js'

const path = '/tmp/mark'
const mark = command({
  name: 'mark',
  run(ctx) {
    if (ctx.initial) return { id: 1, kind: 'read', path: ctx.args[0] ?? path, type: 'file' }
    if (ctx.reply?.type === 'missing')
      return { data: Uint8Array.of(7), id: 2, kind: 'write', path, type: 'file' }
    if (ctx.reply?.type === 'denied') return { code: 13, type: 'exit' }
    if (ctx.reply?.type === 'ok' && !ctx.reply.bytes.length) return { code: 0, type: 'exit' }
    return { type: 'fail' }
  },
})
const probe = command({
  name: 'probe',
  run(ctx) {
    if (ctx.initial) return { commands: [{ name: 'mark' }], type: 'pipeline' }
    if (ctx.code) return { code: ctx.code, type: 'exit' }
    if (!ctx.reply) return { id: 1, kind: 'read', path, type: 'file' }
    if (ctx.reply.type === 'ok' && ctx.reply.bytes.length === 1) {
      const code = ctx.reply.bytes[0]
      if (code !== undefined) return { code, type: 'exit' }
    }
    return { type: 'fail' }
  },
})

await using os = await Os.create({ programs: [mark, probe] })
const view = os.scope({
  limits: { fuel: 6, ioBytes: 2 },
  permissions: { read: ['/tmp'], write: ['/tmp'] },
  programs: ['mark', 'probe'],
})
const empty = { stderr: new Uint8Array(), stdout: new Uint8Array(), truncated: false }
const input = { name: 'probe' }
const restricted = view.scope({ programs: ['probe'] }).scope({})

assert.deepEqual(await view.command.exec({ name: 'mark' }), {
  ...empty,
  code: 0,
  fuel: 3,
  status: 'exited',
})
assert.deepEqual(await os.command.exec({ args: ['/work/log'], name: 'mark' }), {
  ...empty,
  code: 13,
  fuel: 2,
  status: 'exited',
})
assert.throws(() => restricted.command.spawn({ name: 'mark' }), new Os.HostError('denied'))
assert.deepEqual(await restricted.command.exec(input), { ...empty, fuel: 1, status: 'failed' })
process.stdout.write('command allow=0 deny=denied child=failed:1\n')

// Only the child in this job can supply the mark. Each process takes three steps.
assert.deepEqual(await view.scope({}).command.exec(input), {
  ...empty,
  code: 7,
  fuel: 6,
  status: 'exited',
})
const bare = view.scope({ permissions: {} }).scope({})
assert.deepEqual(await bare.command.exec(input), { ...empty, code: 13, fuel: 4, status: 'exited' })
process.stdout.write('scratch private=7:6 none=13:4\n')

// The child writes one byte and the parent reads one. Neither alone exceeds either cap.
for (const limits of [{ fuel: 5 }, { ioBytes: 1 }]) {
  const low = view.scope({ limits }).scope({})
  assert.deepEqual(await low.command.exec(input), { ...empty, fuel: 5, status: 'limited' })
}
process.stdout.write('pipeline fuel=5:limited io=1:limited\n')
