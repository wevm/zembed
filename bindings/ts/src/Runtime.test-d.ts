/**
 * Checks event narrowing and the host tool boundary.
 * @module
 */
import type { CellEvent, Json, Tool } from 'zembed'

declare const event: CellEvent
if (event.type === 'tool') {
  expectTypeOf(event.input).toEqualTypeOf<Json>()
  // @ts-expect-error Only timers have delays.
  void event.delayMs
}
// @ts-expect-error A tool must return a JSON value.
const invalid: Tool = () => undefined
void invalid
