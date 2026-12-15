/**
 * Attach JSON context and single-use bytes to one cell, and receive its messages as events.
 * @module
 */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The source stays fixed. Only the context changes between cells.
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  const data = cell.bytes.take('input')
  cell.emit('progress', { user: cell.context.user, length: data.length })
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { bytes: { input: new Uint8Array([1, 2, 3]) }, context: { items: [1, 2], user: 'Ada' } },
)
try {
  // The message arrives as an event before the text.
  console.log(cell.state.events)
} finally {
  cell.close()
}
