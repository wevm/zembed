// Answer a synchronous call that the sandbox does not supply, while the cell waits inside it.
// Sync tools need an xcframework built with `zig build swift -Dlib=web`, as Rust needs its `web`
// feature.
import Zembed

let sandbox = try await Sandbox.with(
  tool("ledger").syncAction("total") { _ in .number(42) })

// The guest reads the approval without `await`, so the cell stops inside the call.
let cell = try sandbox.js.spawn(
  """
  const approved = tools.ledger.approve('coffee')
  text(approved ? tools.ledger.total() : 0)
  """)
let id = cell.state.pending[0].id

// The answer returns from the call at the same point.
let state = try cell.resolve(id, true)
precondition(state.events == [.output(.text("42"))])
print("42")
