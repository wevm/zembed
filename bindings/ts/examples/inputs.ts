/**
 * Attach JSON context to one cell without interpolating it into the source.
 * @module
 */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The source stays fixed. Only the context changes between cells.
const cell = sandbox.js.spawn(
  `import * as cell from 'zembed:cell'
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')`,
  { context: { items: [1, 2], user: 'Ada' } },
)
try {
  console.log(cell.state.events) // [{ type: 'text', text: 'Ada has 2 items' }]
} finally {
  cell.close()
}
