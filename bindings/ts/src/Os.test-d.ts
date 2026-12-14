/** Check ownership and terminal receipt narrowing. @module */
import { type Net, Os, type Shell } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { fs, javascript, sh } from 'zembed/programs'

await using empty = await Lite.create()
expectTypeOf(empty).not.toHaveProperty('js')
expectTypeOf(empty).not.toHaveProperty('fs')
expectTypeOf(empty.net).toEqualTypeOf<Net.Net>()
// @ts-expect-error Only the owner installs a transport.
empty.scope({ host: {} })
// @ts-expect-error A request must carry a durable identity.
await empty.net.request({ method: 'GET', url: 'https://local.test/' })
// @ts-expect-error Utility argv cannot override a direct request.
await empty.net.request({ argv: ['curl'], id: 'x', method: 'GET', url: 'https://local.test/' })
await using os = await Lite.create({ programs: [javascript()] })
expectTypeOf(os).not.toHaveProperty('fs')
await using disk = await Lite.create({ programs: [fs()] })
expectTypeOf(disk).not.toHaveProperty('js')
await using both = await Os.create()
expectTypeOf(both).not.toHaveProperty('sh')
await using shell = await Lite.create({ programs: [sh()] })
expectTypeOf(shell).not.toHaveProperty('fs')
expectTypeOf(shell).not.toHaveProperty('js')
await using full = await Os.create({ programs: [sh()] })
expectTypeOf(full.sh).toEqualTypeOf(shell.sh)
const script = full.scope({ programs: ['sh', 'printf'] })
expectTypeOf(script.sh.inspect({ source: '' })).toEqualTypeOf<Promise<Shell.Inspection>>()
expectTypeOf(script.sh.exec({ source: '' })).toEqualTypeOf<Promise<Shell.Result>>()
// @ts-expect-error The shell cannot inherit a host environment.
await full.sh.exec({ source: 'printf A', env: {} })
// @ts-expect-error Each program can register only once.
await Lite.create({ programs: [sh(), fs(), sh()] })
expectTypeOf(Os.create({ programs: [fs()] })).toEqualTypeOf<Promise<Os.Os>>()
expectTypeOf(Lite.create({ programs: [javascript(), fs()] })).toEqualTypeOf<Promise<Os.Os>>()
expectTypeOf(both.js).toEqualTypeOf(os.js)
expectTypeOf(both.scope({}).fs).toEqualTypeOf(disk.fs)
const { file } = await disk.fs.readText({ path: 'log' })
// @ts-expect-error Replacement requires a whole-file observation.
await disk.fs.writeText({ file, text: '' })
// @ts-expect-error A second path cannot redirect a guarded edit.
await disk.fs.edit({ file, oldText: 'a', newText: 'b', path: 'other' })
if (file.whole) await disk.fs.writeText({ file, text: 'new' })
// @ts-expect-error Each program can register only once.
await Os.create({ programs: [fs(), fs()] })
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
