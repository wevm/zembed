/**
 * Checks event narrowing and the host tool boundary.
 * @module
 */
import type { Cell, CellEvent, Json, Os, Session, Tool } from 'zembed'

declare const os: Os.Os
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
// @ts-expect-error Only automatic execution accepts tools.
session.spawn({ source: '', tools: {} })

declare const event: CellEvent
if (event.type === 'tool') {
  expectTypeOf(event.input).toEqualTypeOf<Json>()
  // @ts-expect-error Only timers have delays.
  void event.delayMs
}
// @ts-expect-error A tool must return a JSON value.
const invalid: Tool = () => undefined
void invalid
