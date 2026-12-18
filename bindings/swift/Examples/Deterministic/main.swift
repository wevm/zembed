// Replay a seeded cell from its answers and get the same release note.
import Zembed

// The note's id comes from the seed and its time from the clock, which the answers record.
let source = """
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  await tools.publish(`${version} ${id} ${new Date().toISOString()}`)
  """
let seeded = Deterministic(seed: 7, startedAt: 1_797_292_800_000)

let sandbox = try await Sandbox.create()
let first = try sandbox.js.spawn(source, SpawnOptions(deterministic: seeded, id: "release-1"))
guard case .tool(_, "publish", let note, _, _)? = try first.resolve(1, "1.4.0").pending.first else {
  fatalError("expected the publish call")
}
let answers = try first.takeAnswers()

// The replay reads the recorded clock, so it publishes the same note.
let again = try sandbox.js.spawn(source, SpawnOptions(deterministic: seeded, answers: answers, id: "release-1"))
guard case .tool(_, "publish", let replayed, _, _)? = again.state.pending.first else {
  fatalError("expected the publish call")
}
precondition(replayed == note)
precondition(note.string?.hasPrefix("1.4.0 tj1ffa ") == true)
print(note.string?.prefix(12) ?? "")
