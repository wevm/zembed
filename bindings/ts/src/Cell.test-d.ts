/**
 * Checks event narrowing and the tool boundary.
 * @module
 */
import type { Cell, CellEvent, Json, Log, Sandbox, Result, Session } from 'zembed'

// @ts-expect-error Dispatch handlers stay internal to the engine.
expectTypeOf<import('zembed').Tool>()
// @ts-expect-error Lite exposes the same public cell types.
expectTypeOf<import('zembed/lite').Tool>()

declare const os: Sandbox.Sandbox
const session = os.js.session.create()
expectTypeOf(session).toEqualTypeOf<Session>()
expectTypeOf(session.current).toEqualTypeOf<Cell | undefined>()
session.on('text', (item) => {
  expectTypeOf(item.text).toEqualTypeOf<string>()
  // @ts-expect-error Text events never carry a tool argument.
  void item.input
})
session.addEventListener('tool', (item) => expectTypeOf(item.input).toEqualTypeOf<Json>())
session.on('event', (item) => expectTypeOf(item).toEqualTypeOf<CellEvent>())
session.on('message', (item) => {
  expectTypeOf(item.name).toEqualTypeOf<string>()
  expectTypeOf(item.data).toEqualTypeOf<Json>()
})
session.on('log', (item) => expectTypeOf(item.level).toEqualTypeOf<Log['level']>())
session.on('notice', (item) => expectTypeOf(item.text).toEqualTypeOf<string>())
session.on('audio', (item) => {
  expectTypeOf(item.dataUrl).toEqualTypeOf<string>()
  // @ts-expect-error Audio has no image detail.
  void item.detail
})
// @ts-expect-error Unknown event names are not cell effects.
session.on('progress', () => {})
// @ts-expect-error A text listener cannot handle timer events.
session.off('timer', (item: Extract<CellEvent, { type: 'text' }>) => void item.text)
expectTypeOf(os.js.spawn('')).toEqualTypeOf<Cell>()
expectTypeOf(session.spawn('')).toEqualTypeOf<Cell>()
declare const owner: Sandbox.Sandbox<'js' | 'py' | 'sh'>
declare const checkpoint: Uint8Array
expectTypeOf(owner.js.restore({ checkpoint })).toEqualTypeOf<Cell>()
expectTypeOf(owner.py.spawn('').checkpoint()).toEqualTypeOf<Promise<Uint8Array>>()
expectTypeOf(owner.sh.restore({ checkpoint }).result?.value?.stdout).toEqualTypeOf<
  string | undefined
>()
expectTypeOf(owner.scope({}).sh).not.toHaveProperty('spawn')
expectTypeOf(owner.scope({}).py).not.toHaveProperty('restore')
// @ts-expect-error A raw JavaScript snapshot cannot restore a shell script.
owner.sh.restore({ snapshot: checkpoint })
// @ts-expect-error Only positional source is valid.
os.js.spawn({ source: '' })
// @ts-expect-error Sessions reject duplicate sources.
session.spawn('', { source: '' })
// @ts-expect-error Automatic turns also require positional source.
session.exec({ source: '' })
// @ts-expect-error Heap size belongs to the session.
session.spawn('', { limits: { memoryBytes: 1 << 20 } })
expectTypeOf(session.exec('', { tools: ['market'] })).toEqualTypeOf<Promise<Result>>()
// @ts-expect-error Manual turns do not dispatch tools.
session.spawn('', { tools: [] })
// @ts-expect-error Sessions cannot install handlers.
await session.exec('', { tools: {} })
// @ts-expect-error Tool grants take names, not callbacks.
await session.exec('', { tools: { price: () => 21 } })

declare const event: CellEvent
if (event.type === 'tool') {
  expectTypeOf(event.input).toEqualTypeOf<Json>()
  // @ts-expect-error Only timers have delays.
  void event.delayMs
}
// @ts-expect-error Manual replies must contain a JSON value.
session.current?.resolve({ id: 1, value: undefined })

declare const result: Result
expectTypeOf(result.logs).toEqualTypeOf<readonly Log[]>()
if (result.status === 'ok') expectTypeOf(result.value).toEqualTypeOf<Json | undefined>()
// @ts-expect-error Only a finished run carries a value.
if (result.status === 'failed') void result.value
