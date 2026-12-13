/**
 * Checks event narrowing and the host tool boundary.
 * @module
 */
import type { Cell, CellEvent, Json, Runtime, Session, Tool } from 'zembed'

declare const runtime: Runtime.Runtime
const session = runtime.sessions.open()
expectTypeOf(session).toEqualTypeOf<Session>()
expectTypeOf(session.current).toEqualTypeOf<Cell | undefined>()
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
