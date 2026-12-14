/** Check command installation, poll types and receipt narrowing. @module */
import { type Command, Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { command, fs, javascript, network, sh } from 'zembed/programs'

const ok = command({
  name: 'ok',
  run(ctx) {
    expectTypeOf(ctx).toEqualTypeOf<Command.Context>()
    return { code: 0, type: 'exit' }
  },
})
await using empty = await Os.create()
expectTypeOf(empty).not.toHaveProperty('command')
await using utility = await Lite.create({ programs: [network('curl')] })
expectTypeOf(utility.scope({}).command).toEqualTypeOf<Command.Commands>()
expectTypeOf(utility).not.toHaveProperty('fs')
// @ts-expect-error Only explicit HTTPS utilities can use this adapter.
network('sh')
await using os = await Lite.create({ programs: [ok] })
expectTypeOf(os).not.toHaveProperty('fs')
expectTypeOf(os).not.toHaveProperty('js')
await using full = await Os.create({ programs: [javascript(), ok, fs()] })
expectTypeOf(full.scope({}).command).toEqualTypeOf(os.command)
await using shell = await Lite.create({ files: { '/work/log': 'A' }, programs: [sh()] })
expectTypeOf(shell.scope({ programs: ['cat'] }).command).toEqualTypeOf(os.command)
expectTypeOf(shell).not.toHaveProperty('fs')
const result = await os.command.spawn({ name: 'ok' }).wait()
if (result.status === 'exited') expectTypeOf(result.code).toEqualTypeOf<number>()
else {
  // @ts-expect-error A non-exit receipt has no code.
  void result.code
}
// @ts-expect-error A poll must finish synchronously.
command({ name: 'async', run: async () => ({ type: 'yield' }) })
// @ts-expect-error Commands take bytes, never implicit text input.
await os.command.exec({ name: 'ok', stdin: 'text' })
