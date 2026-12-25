/** Check ownership and terminal receipt narrowing. @module */
import { Runtime, type Json } from 'zembed'
import { Runtime as Lite } from 'zembed/lite'
import { fs, javascript, network, tool } from 'zembed/tools'
import { z } from 'zod'
import { memory } from 'zembed/stores'

const store = memory()
expectTypeOf(store).toEqualTypeOf<Runtime.Store>()
await using restored = await Lite.restore({ tools: [fs()], store })
expectTypeOf(restored).not.toHaveProperty('js')
expectTypeOf(restored.scope({})).not.toHaveProperty('store')
// @ts-expect-error Restore requires an existing store.
await Runtime.restore({})
// @ts-expect-error Only creation can seed files.
await Runtime.restore({ files: {}, store })
// @ts-expect-error A stored volume needs the filesystem tool.
await Lite.restore({ tools: [javascript()], store })

await using empty = await Lite.create()
expectTypeOf(empty).not.toHaveProperty('js')
expectTypeOf(empty).not.toHaveProperty('fs')
await using os = await Lite.create({ tools: [javascript()] })
expectTypeOf(os).not.toHaveProperty('fs')
await using disk = await Lite.create({ tools: [fs()] })
expectTypeOf(disk).not.toHaveProperty('js')
await using both = await Runtime.create()
// A transport takes the shape of fetch. Guest fetch is the only caller, so the host's `net`
// holds receipts and no fetch.
await using online = await Runtime.create({
  permissions: { net: ['api.example.org'] },
  tools: [network({ transport: fetch }), tool({ name: 'market', actions: { price: () => 21 } })],
})
expectTypeOf(online.net).not.toHaveProperty('fetch')
expectTypeOf(online.net.uncertain()).toEqualTypeOf<Promise<readonly Runtime.Net.Uncertain[]>>()
expectTypeOf(await online.market.price()).toEqualTypeOf<number>()
// @ts-expect-error A network registration needs a transport.
network({})
expectTypeOf(Runtime.create({ tools: [fs()] })).toEqualTypeOf<Promise<Runtime.Runtime>>()
expectTypeOf(Lite.create({ tools: [javascript(), fs()] })).toEqualTypeOf<Promise<Runtime.Runtime>>()
expectTypeOf(both.js).toEqualTypeOf(os.js)
expectTypeOf(both.scope({}).fs).toEqualTypeOf(disk.fs)
expectTypeOf(await disk.fs.readFile('log')).toEqualTypeOf<Uint8Array>()
expectTypeOf(await disk.fs.readFile('log', 'utf8')).toEqualTypeOf<string>()
// @ts-expect-error The host requires a positional path.
await disk.fs.readText({ path: 'log' })
// @ts-expect-error Byte writes distinguish creation from replacement.
await disk.fs.writeFile('log', 'text', { mode: 'append' })
const { file } = await disk.fs.readText('log')
// @ts-expect-error A partial observation cannot authorize replacement across the whole file.
await disk.fs.edit(file, { oldText: 'a', newText: 'b', replaceAll: true })
// @ts-expect-error Replacement requires a whole-file observation.
await disk.fs.writeText(file, '')
// @ts-expect-error A second path cannot redirect a guarded edit.
await disk.fs.edit(file, { oldText: 'a', newText: 'b', path: 'other' })
if (file.whole) await disk.fs.writeText(file, 'new')
// @ts-expect-error Each tool can register only once.
await Runtime.create({ tools: [fs(), fs()] })
const market = tool({ actions: { price: (units: number) => units * 21 }, name: 'market' })
await using owner = await Runtime.create({ tools: [market] })
expectTypeOf(owner.market.price(2)).toEqualTypeOf<Promise<number>>()
expectTypeOf(owner.scope({}).market).toEqualTypeOf(owner.market)
// @ts-expect-error The price action accepts a number.
await owner.market.price('two')
// @ts-expect-error Only registered actions exist.
await owner.market.sell(2)
expectTypeOf(owner.declarations()).toEqualTypeOf<Promise<string>>()
expectTypeOf(owner.scope({}).declarations()).toEqualTypeOf<Promise<string>>()
await using priced = await Runtime.create({
  tools: [
    tool({
      actions: {
        described: { description: 'Returns its input.', run: (input) => input },
        quote: {
          description: 'Quotes.',
          input: z.object({ units: z.number() }),
          run: (input) => ({ cents: input.units * 21, units: input.units }),
        },
        ticker: {
          input: z.string().transform((symbol) => symbol.length),
          run: (length) => length * 2,
        },
      },
      name: 'market',
    }),
  ],
})
expectTypeOf(priced.market.described).parameter(0).toEqualTypeOf<Json | undefined>()
expectTypeOf(priced.market.quote({ units: 2 })).toEqualTypeOf<
  Promise<{ cents: number; units: number }>
>()
// A transform types `run` with its output and the host call with its input.
expectTypeOf(priced.market.ticker('ZMB')).toEqualTypeOf<Promise<number>>()
// @ts-expect-error A schema types the input.
await priced.market.quote({ units: 'two' })
tool({
  actions: {
    // @ts-expect-error `run` receives the schema's output.
    quote: { input: z.object({ units: z.number() }), run: (input) => input.symbol },
  },
  name: 'market',
})
tool({
  actions: {
    // @ts-expect-error An action without a schema receives JSON.
    echo: { run: (input) => input.length },
  },
  name: 'market',
})
// @ts-expect-error Reject the former grant key.
os.scope({ programs: [] })
const view = os.scope({ tools: ['js'] })
expectTypeOf(view.revoke).toEqualTypeOf<() => void>()
expectTypeOf(os).not.toHaveProperty('revoke')
expectTypeOf<typeof import('zembed')>().not.toHaveProperty('Sandbox')
// @ts-expect-error Only the owner can restore or drive cells.
view.js.session.create()
expectTypeOf(view).not.toExtend<AsyncDisposable>()
// @ts-expect-error Only the owner can install tools.
os.scope({ tools: [javascript()] })
// @ts-expect-error Tools take name lists on views.
os.scope({ permissions: { run: ['js'] } })
// @ts-expect-error Only the owner can close.
await view.close()
// @ts-expect-error A run cannot replace the tool registry.
await view.js.exec('', { tools: {} })
// @ts-expect-error The interpreter accepts source, not a command.
await view.js.exec({ command: 'js' })
// @ts-expect-error Source cannot appear in the options.
await os.js.exec('', { source: '' })
// @ts-expect-error A view requires positional source.
await view.js.exec({ source: '' })
declare const invocation: import('zembed/tools').Invocation
expectTypeOf(invocation.runtime.js.exec('')).toEqualTypeOf<Promise<Runtime.Result>>()
// @ts-expect-error Nested calls have no session methods.
invocation.runtime.js.session.create()
const result = await view.js.exec('text(42)')
expectTypeOf(result.stored).toEqualTypeOf<Readonly<Record<string, Json>>>()
if (result.status === 'failed') {
  expectTypeOf(result.error.message).toEqualTypeOf<string>()
  // @ts-expect-error Only a limited run names a limit.
  void result.limit
}
if (result.status === 'denied') expectTypeOf(result.tool).toEqualTypeOf<string>()
if (result.status === 'limited')
  expectTypeOf(result.limit).toEqualTypeOf<'fuel' | 'memoryBytes' | 'operations' | 'outputBytes'>()
// @ts-expect-error Success is ok, never exited.
if (result.status === 'exited') void result
