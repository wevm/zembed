/** Check ownership and terminal receipt narrowing. @module */
import { type Net, Os, type Shell } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { fs, javascript, python, sh } from 'zembed/programs'
import { memory } from 'zembed/stores'

const store = memory()
expectTypeOf(store).toEqualTypeOf<Os.Store>()
await using restored = await Lite.restore({ programs: [fs()], store })
expectTypeOf(restored).not.toHaveProperty('js')
expectTypeOf(restored.scope({})).not.toHaveProperty('store')
// @ts-expect-error Restore requires an existing store.
await Os.restore({})
// @ts-expect-error Only creation can seed files.
await Os.restore({ files: {}, store })
// @ts-expect-error A stored volume needs the filesystem program.
await Lite.restore({ programs: [javascript()], store })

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
await using full = await Os.create({ programs: [sh(), python(), fs(), javascript()] })
expectTypeOf(full.sh).toEqualTypeOf(shell.sh)
const script = full.scope({ programs: ['sh', 'printf'] })
expectTypeOf(script.sh.inspect({ source: '' })).toEqualTypeOf<Promise<Shell.Inspection>>()
expectTypeOf(script.sh.exec({ source: '' })).toEqualTypeOf<Promise<Shell.Result>>()
// @ts-expect-error The shell cannot inherit a host environment.
await full.sh.exec({ source: 'printf A', env: {} })
// @ts-expect-error Each program can register only once.
await Lite.create({ programs: [sh(), fs(), sh()] })
expectTypeOf(both).not.toHaveProperty('py')
await using py = await Lite.create({ programs: [python()] })
expectTypeOf(py).not.toHaveProperty('fs')
expectTypeOf(py).not.toHaveProperty('js')
// @ts-expect-error Each program can register only once.
await Lite.create({ programs: [python(), sh(), python()] })
expectTypeOf(full.scope({}).py).toEqualTypeOf(py.py)
expectTypeOf(full.fs).toEqualTypeOf(both.fs)
expectTypeOf(full.py.command({ argv: ['python'] })).toEqualTypeOf<Promise<Os.PythonResult>>()
// @ts-expect-error Python registration cannot grant a tool.
python({ tools: { echo: () => 1 } })
// @ts-expect-error A Python run has no host file override.
await py.py.exec({ source: '', files: {} })
expectTypeOf(Os.create({ programs: [fs()] })).toEqualTypeOf<Promise<Os.Os>>()
expectTypeOf(Lite.create({ programs: [javascript(), fs()] })).toEqualTypeOf<Promise<Os.Os>>()
expectTypeOf(both.js).toEqualTypeOf(os.js)
expectTypeOf(both.scope({}).fs).toEqualTypeOf(disk.fs)
const { file } = await disk.fs.readText({ path: 'log' })
const handle = await disk.fs.open({ path: 'log' })
expectTypeOf(handle).not.toHaveProperty('id')
expectTypeOf(await handle.dup()).toEqualTypeOf(handle)
expectTypeOf(await handle.read({ length: 1, offset: 0n })).toEqualTypeOf<Uint8Array>()
expectTypeOf(handle.readInto({ buffer: new Uint8Array(3), offset: 0n })).toEqualTypeOf<
  Promise<number>
>()
// @ts-expect-error The destination sets the read length.
await handle.readInto({ length: 3 })
// @ts-expect-error Offsets count bytes as bigint.
await handle.readInto({ buffer: new Uint8Array(1), offset: 1 })
// @ts-expect-error The issuing view binds the handle, not an application id.
await handle.read({ id: 1, length: 1 })
await handle.close()
// @ts-expect-error Patches require the version of an observation.
await disk.fs.applyPatch({ patch: '', path: '/work' })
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
