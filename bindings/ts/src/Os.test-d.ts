/** Check ownership and terminal receipt narrowing. @module */
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { javascript } from 'zembed/programs'

expectTypeOf<Lite.create.Options>().toEqualTypeOf<Os.create.Options>()
expectTypeOf(Lite.create()).toEqualTypeOf<Promise<Os.Os>>()
await using os = await Os.create()
const view = os.scope({ programs: ['js'], tools: [] })
expectTypeOf<typeof import('zembed')>().not.toHaveProperty('Runtime')
// @ts-expect-error Only the owner can restore or drive cells.
view.js.session.create()
expectTypeOf(view).not.toExtend<AsyncDisposable>()
// @ts-expect-error Only the owner can install programs.
os.scope({ programs: [javascript()] })
// @ts-expect-error Programs and tools take name lists on views.
os.scope({ permissions: { run: ['js'] } })
// @ts-expect-error Only the owner can close.
await view.close()
// @ts-expect-error A run cannot replace the tool registry.
await view.js.exec({ source: '', tools: {} })
// @ts-expect-error The interpreter accepts source, not a command.
await view.js.exec({ command: 'js' })
const result = await view.js.exec({ source: 'text(42)' })
if (result.status === 'exited') expectTypeOf(result.code).toEqualTypeOf<0>()
if (result.status === 'failed') {
  expectTypeOf(result.reason).toEqualTypeOf<'guest' | 'permission-denied'>()
  // @ts-expect-error Failures have no exit code.
  void result.code
}
