/** Check ownership and terminal receipt narrowing. @module */
import { Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs, javascript, tool } from 'zembed/tools'
import { memory } from 'zembed/stores'

const store = memory()
expectTypeOf(store).toEqualTypeOf<Sandbox.Store>()
await using restored = await Lite.restore({ tools: [fs()], store })
expectTypeOf(restored).not.toHaveProperty('js')
expectTypeOf(restored.scope({})).not.toHaveProperty('store')
// @ts-expect-error Restore requires an existing store.
await Sandbox.restore({})
// @ts-expect-error Only creation can seed files.
await Sandbox.restore({ files: {}, store })
// @ts-expect-error A stored volume needs the filesystem tool.
await Lite.restore({ tools: [javascript()], store })

await using empty = await Lite.create()
expectTypeOf(empty).not.toHaveProperty('js')
expectTypeOf(empty).not.toHaveProperty('fs')
await using os = await Lite.create({ tools: [javascript()] })
expectTypeOf(os).not.toHaveProperty('fs')
await using disk = await Lite.create({ tools: [fs()] })
expectTypeOf(disk).not.toHaveProperty('js')
await using both = await Sandbox.create()
expectTypeOf(Sandbox.create({ tools: [fs()] })).toEqualTypeOf<Promise<Sandbox.Sandbox>>()
expectTypeOf(Lite.create({ tools: [javascript(), fs()] })).toEqualTypeOf<Promise<Sandbox.Sandbox>>()
expectTypeOf(both.js).toEqualTypeOf(os.js)
expectTypeOf(both.scope({}).fs).toEqualTypeOf(disk.fs)
const { file } = await disk.fs.readText({ path: 'log' })
// @ts-expect-error Replacement requires a whole-file observation.
await disk.fs.writeText({ file, text: '' })
// @ts-expect-error A second path cannot redirect a guarded edit.
await disk.fs.edit({ file, oldText: 'a', newText: 'b', path: 'other' })
if (file.whole) await disk.fs.writeText({ file, text: 'new' })
// @ts-expect-error Each tool can register only once.
await Sandbox.create({ tools: [fs(), fs()] })
const market = tool({ actions: { price: (units: number) => units * 21 }, name: 'market' })
await using owner = await Sandbox.create({ tools: [market] })
expectTypeOf(owner.market.price(2)).toEqualTypeOf<Promise<number>>()
expectTypeOf(owner.scope({}).market).toEqualTypeOf(owner.market)
// @ts-expect-error The price action accepts a number.
await owner.market.price('two')
// @ts-expect-error Only registered actions exist.
await owner.market.sell(2)
// @ts-expect-error Reject the former grant key.
os.scope({ programs: [] })
const view = os.scope({ tools: ['js'] })
expectTypeOf(view.revoke).toEqualTypeOf<() => void>()
expectTypeOf(os).not.toHaveProperty('revoke')
expectTypeOf<typeof import('zembed')>().not.toHaveProperty('Runtime')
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
expectTypeOf(invocation.sandbox.js.exec('')).toEqualTypeOf<Promise<Sandbox.Result>>()
// @ts-expect-error Nested calls have no session methods.
invocation.sandbox.js.session.create()
const result = await view.js.exec('text(42)')
if (result.status === 'exited') expectTypeOf(result.code).toEqualTypeOf<0>()
if (result.status === 'failed') {
  expectTypeOf(result.reason).toEqualTypeOf<'guest' | 'permission-denied'>()
  // @ts-expect-error Failures have no exit code.
  void result.code
}
