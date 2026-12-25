// Save a waiting turn and carry its answer into the next module.
import Zembed

let runtime = try await Runtime.create()
let checkpoint = try {
  let session = try runtime.js.session.create()
  let turn = try session.spawn("const count = await tools.count()")
  return try turn.snapshot()
}()

// Restore the original call rather than dispatching it again.
let resumed = try runtime.js.session.restore(checkpoint)
guard let active = try resumed.current(), let call = active.state.pending.first else { fatalError("missing call") }
let settled = try active.resolve(call.id, 41)
precondition(settled.status == .ok)

let result = try await resumed.exec("count + 1")
precondition(result.value == 42)
print(result.value!)
