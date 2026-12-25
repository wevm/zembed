// Attach JSON context and single-use bytes to one cell, and receive its messages as events.
import Zembed

let runtime = try await Runtime.create()

// The source stays fixed. Only the context changes between cells.
let cell = try runtime.js.spawn(
  """
  import * as cell from 'zembed:cell'
  const data = cell.bytes.take('input')
  cell.emit('progress', { user: cell.context.user, length: data.length })
  text(cell.context.user + ' has ' + cell.context.items.length + ' items')
  """,
  SpawnOptions(context: ["user": "Ada", "items": [1, 2]], bytes: ["input": [1, 2, 3]]))

// The message arrives as an event before the text and never joins the output.
let events = cell.state.events
guard events.count == 2, case .message(_, let data) = events[0], case .output(.text(let text)) = events[1] else {
  fatalError("expected a message and a text event")
}
precondition(data == ["user": "Ada", "length": 3])
precondition(text == "Ada has 2 items")
print(text)
