// Rebuild a deterministic cell after a restart from its stored answers.
import Zembed

// The harness keeps answers, not snapshots. The same seed and answers rebuild the cell.
let source = """
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  const ok = await tools.approve(version)
  text(ok ? `ship ${version} ${id}` : 'hold')
  """
let seeded = Deterministic(seed: 7, startedAt: 1_797_292_800_000)
let sandbox = try await Sandbox.create()

// The first process answers `version`, stores the answers and stops.
let first = try sandbox.js.spawn(source, SpawnOptions(deterministic: seeded, id: "release-1"))
try first.resolve(1, "1.4.0")
let stored = try first.takeAnswers()

// The next process replays them under the run's id and waits on `approve` again.
let cell = try sandbox.js.spawn(source, SpawnOptions(deterministic: seeded, answers: stored, id: "release-1"))
guard case .tool(let id, "approve", _, _, _)? = cell.state.pending.first else { fatalError("expected the approve call") }
let events = try cell.resolve(id, true).events
precondition(events == [.output(.text("ship 1.4.0 tj1ffa"))])
print(events)
