// Replay a seeded cell with the same answer and get the same release note.
import Zembed

// The note's time and id come from the seed, not the machine, so a replay repeats them.
func release(_ sandbox: Sandbox) throws -> [Event] {
  let cell = try sandbox.js.spawn(
    """
    const id = Math.random().toString(36).slice(2, 8)
    const version = await tools.version()
    text(`${version} ${id} ${new Date().toISOString()}`)
    """,
    SpawnOptions(deterministic: Deterministic(seed: 7, startedAt: 1_797_292_800_000)))
  guard let call = cell.state.pending.first else { fatalError("expected the version call") }
  return try cell.resolve(call.id, "1.4.0", now: 1_797_327_000_000).events
}

let sandbox = try Sandbox.create()
let events = try release(sandbox)
precondition(events == [.output(.text("1.4.0 tj1ffa 2026-12-15T09:30:00.000Z"))])
let replayed = try release(sandbox)
precondition(replayed == events)
print(events)
