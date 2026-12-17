// Save a waiting turn and carry its answer into the next module.
import Zembed

let sandbox = try await Sandbox.create()
let checkpoint = try {
  let session = try sandbox.js.session.create()
  let turn = try session.spawn("const count = await tools.count()")
  return try turn.snapshot()
}()

// Restore the original call rather than dispatching it again.
let resumed = try sandbox.js.session.restore(checkpoint)
guard let active = try resumed.current(), let call = active.state.pending.first else { fatalError("missing call") }
let settled = try active.resolve(call.id, 41)
precondition(settled.status == .ok)

let result = try await resumed.exec("count + 1")
precondition(result.value == 42)
print(result.value!)
