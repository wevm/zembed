/**
 * Checks event narrowing and the program boundary.
 * @module
 */
import type { Cell, CellEvent, Json, Sandbox, Result, Session } from 'zembed'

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
// @ts-expect-error Unknown event names are not cell effects.
session.on('message', () => {})
// @ts-expect-error A text listener cannot handle timer events.
session.off('timer', (item: Extract<CellEvent, { type: 'text' }>) => void item.text)
// @ts-expect-error Heap size belongs to the session.
session.spawn({ source: '', limits: { memoryBytes: 1 << 20 } })
expectTypeOf(session.exec({ programs: ['market'], source: '' })).toEqualTypeOf<Promise<Result>>()
// @ts-expect-error Manual turns do not dispatch programs.
session.spawn({ source: '', programs: [] })
// @ts-expect-error Sessions cannot install handlers.
await session.exec({ source: '', tools: {} })
// @ts-expect-error Program grants take names, not callbacks.
await session.exec({ source: '', programs: { price: () => 21 } })

declare const event: CellEvent
if (event.type === 'tool') {
  expectTypeOf(event.input).toEqualTypeOf<Json>()
  // @ts-expect-error Only timers have delays.
  void event.delayMs
}
// @ts-expect-error Manual replies must contain a JSON value.
session.current?.resolve({ id: 1, value: undefined })
