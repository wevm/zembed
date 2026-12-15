/**
 * Attach JSON context to one cell and receive its one-way messages as events.
 * @module
 */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The source stays fixed. Only the context changes between cells.
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  cell.emit('progress', { user: cell.context.user })
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { context: { items: [1, 2], user: 'Ada' } },
)
try {
  // The message arrives as an event before the text.
  console.log(cell.state.events)
} finally {
  cell.close()
}
